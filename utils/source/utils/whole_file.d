//! writeWhole: writes a file whole or not at all. Its bytes go to a file of its own next to
//! it ("<name>.<random>.part", a long name cut: partNameOf; made new: no file there is written over or followed as a
//! link), which takes the place of the file once they are all there: a file written over
//! stays as it was if the writing fails, and a writing refused before its first byte leaves
//! nothing behind. Written over, a file keeps its mode (and its group, if the user may give it),
//! and a link stays, the file it leads to replaced: to the user it is the same file, written
//! anew. writeWholeOwnerOnly makes a file only its owner reads and writes (a
//! secret in it: the token of a server), whatever mode the file had.
module utils.whole_file;

import utils.tr_text : TrText, TrTextException;

//! The file can't be written: "<path asked for>: <why, of the system>". A type of its own, not to be taken for what stopped
//! `fill`
class WriteRefused : TrTextException
{
    this(TrText text, string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(text, file, line);
    }
}

//! @brief Writes the file `path` with the bytes `fill` gives, whole or not at all; a file
//! there is replaced (of a link, the one it leads to), unless it is read-only (Windows refuses it at the end only). The
//! ".part" file is made at the first bytes (or once `fill` is done, for a file of none): if `fill` throws before them,
//! nothing is made. Whatever stops it midway, an Error of `fill` too, the file there stays as it was and nothing of what
//! was written is left
//! @param fill - gives the bytes in order to `write`; may throw to stop
//! @throws what `fill` throws; WriteRefused if the file can't be written
void writeWhole(string path, scope void delegate(scope void delegate(const(ubyte)[] bytes) write) fill)
{
    string file;
    told(path, () { file = fileOfLink(path); });
    writeWholeAs(path, file, fill, false);
}

// Runs `step`, a call of the system for the file asked for as `path`: refused, it is told by that path and why, not by
// the file beside it, which nobody asked for
private void told(string path, scope void delegate() step)
{
    import std.exception : ErrnoException;
    import std.file : FileException;
    import utils.tr_text : plainText;

    string why;
    // The system's words alone are not public in Phobos: out of a message of its own with no name in it
    try
        step();
    catch (ErrnoException e)
        why = path ~ ": " ~ new ErrnoException(null, e.errno).msg[" (".length .. $ - ")".length];
    catch (FileException e)
        why = e.errno == 0 ? e.msg : path ~ new FileException("", e.errno).msg; // ": <why>"
    if (why !is null)
        throw new WriteRefused(plainText(why));
}

// The file `path` leads to if it is a link, one not made yet too; else `path`
private string fileOfLink(string path)
{
    version (Posix)
    {
        import std.file : FileException, isSymlink, readLink;
        import std.path : buildPath, dirName;

        enum mostLinks = 40; // as the systems follow
        static bool isLink(string p)
        {
            try
                return isSymlink(p);
            catch (FileException)
                return false; // nothing there
        }

        foreach (_; 0 .. mostLinks)
        {
            if (!isLink(path))
                return path;
            path = buildPath(dirName(path), readLink(path)); // an absolute one takes the place of all
        }
        throw new FileException(path, "too many links");
    }
    else
        return path;
}

// writeWhole of the file `path` (no link followed), its file the owner's only if `ownerOnly`
// @param asked - the path its caller gave: an error names it
private void writeWholeAs(string asked, string path,
    scope void delegate(scope void delegate(const(ubyte)[] bytes) write) fill, bool ownerOnly)
{
    import std.file : rename;
    import std.path : baseName, buildPath, dirName;
    import std.stdio : File;
    import utils.secure_random : secureRandomId;

    version (Posix)
    {
        import core.sys.posix.sys.stat : fchmod, stat, stat_t;
        import core.sys.posix.sys.types : uid_t;
        import core.sys.posix.unistd : access, fchown, W_OK;
        import std.conv : octal;
        import std.exception : ErrnoException;
        import std.string : toStringz;

        stat_t old;
        const keepsMode = !ownerOnly && stat(path.toStringz, &old) == 0;
        // A rename asks only the folder: a file the user may not write would be replaced
        if (keepsMode && access(path.toStringz, W_OK) != 0)
            told(asked, () { throw new ErrnoException(null); });
    }

    // A name nobody else has: a file of the user named "<path>.part" is none of its business
    const part = buildPath(dirName(path), partNameOf(baseName(path), secureRandomId()[0 .. 12]));
    File file;
    bool made; // the .part file is made: only then it removes it
    void make()
    {
        version (Posix)
        {
            import core.sys.posix.fcntl : O_CREAT, O_EXCL, O_WRONLY, open;

            // New or nothing: O_EXCL follows no link and opens no file there. One that takes the mode of the file there is
            // the owner's till it has it
            const fd = open(part.toStringz, O_WRONLY | O_CREAT | O_EXCL, ownerOnly || keepsMode ? octal!600 : octal!666);
            if (fd < 0)
                throw new ErrnoException(null);
            made = true;
            file.fdopen(fd, "wb");
        }
        else
        {
            file = File(part, "wb");
            made = true;
        }
    }

    bool done;
    // Whatever stops it, an Error of `fill` too
    scope (exit)
        if (!done)
            removePart(file, made ? part : null);
    fill((const(ubyte)[] bytes) {
        told(asked, () {
            if (!made)
                make();
            file.rawWrite(bytes);
        });
    });
    if (!made)
        told(asked, &make);
    version (Posix)
        if (keepsMode)
        {
            // The group first: a change of it may drop bits of the mode. As far as they can be given: a group the user
            // isn't in is not theirs to give, some disks of a network take no mode, and the bytes are what was asked
            cast(void) fchown(file.fileno, cast(uid_t) -1, old.st_gid);
            cast(void) fchmod(file.fileno, old.st_mode & octal!777);
        }
    told(asked, () {
        file.close();
        rename(part, path);
    });
    done = true;
}

// The name of the file beside a file `name` its bytes go to first. A long one is cut by as many letters as are added: the
// name is never longer than one that fits, whether the system counts bytes or letters
private string partNameOf(string name, string random) pure nothrow @safe
{
    const added = "." ~ random ~ ".part";
    enum size_t short_ = 100; // bytes: with what is added it fits any system, and has more letters than are cut
    if (name.length > short_)
        foreach (_; 0 .. added.length)
        {
            while (name.length > 1 && (name[$ - 1] & 0xC0) == 0x80) // the bytes of a letter after its first
                name = name[0 .. $ - 1];
            name = name[0 .. $ - 1];
        }
    return name ~ added;
}

// Closes `file` if it is open and removes the file `part` it made (null: it made none), as far as it can
private void removePart(ref imported!"std.stdio".File file, string part) nothrow
{
    import std.file : exists, remove;

    try
    {
        if (file.isOpen)
            file.close();
    }
    catch (Exception)
    {
    }
    try
    {
        if (part !is null && exists(part))
            remove(part);
    }
    catch (Exception)
    {
    }
}

//! @brief As writeWhole, and the file is its owner's only: mode 0600 on Posix, a file there
//! of another mode too. Windows: as writeWhole (the folder's access rules apply)
void writeWholeOwnerOnly(string path, scope void delegate(scope void delegate(const(ubyte)[] bytes) write) fill)
{
    writeWholeAs(path, path, fill, true);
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

@("writeWhole: fill stopped by an Error leaves nothing of what it wrote")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : buildPath;

    const folder = testFolder("error");
    scope (exit)
        rmdirRecurse(folder);
    bool thrown;
    try
        writeWhole(buildPath(folder, "a.bin"), (scope write) { write([1, 2]); throw new Error("a bug"); });
    catch (Error e)
        thrown = e.msg == "a bug";
    assert(thrown && filesOf(folder).length == 0);
}

@("writeWhole: a file of the longest name a system takes is written, whatever its letters")
unittest
{
    import std.array : replicate;
    import std.file : exists, rmdirRecurse;
    import std.path : buildPath;

    const folder = testFolder("long");
    scope (exit)
        rmdirRecurse(folder);
    // Windows takes a whole path of 259 letters at most, its folder counted in
    version (Windows)
        const longest = 259 - (folder.length + 1) - ".bin".length;
    else
        enum longest = 251;
    foreach (name; ["a".replicate(longest) ~ ".bin", "я".replicate(120) ~ ".bin"]) // 244 bytes the second
    {
        const path = buildPath(folder, name);
        writeWhole(path, (scope write) { write([1]); });
        assert(exists(path) && filesOf(folder).length == 1, name);
        rmdirRecurse(folder);
        testFolder("long");
    }
}

@("partNameOf: no longer than a long name, in bytes and in letters; a short one whole in it")
unittest
{
    import std.algorithm.searching : startsWith;
    import std.array : replicate;
    import std.utf : count, validate;

    assert(partNameOf("a.bin", "0123456789ab") == "a.bin.0123456789ab.part");
    foreach (name; ["a".replicate(255), "я".replicate(127), "日".replicate(85), "\xFF".replicate(200)])
    {
        const part = partNameOf(name, "0123456789ab");
        assert(part.length <= name.length && name.startsWith(part[0 .. $ - 18]));
        if (name[0] == 0xFF)
            continue; // a name of no UTF-8 is cut all the same
        validate(part);
        assert(count(part) <= count(name));
    }
}

@("writeWhole: a file that can't be written is told by the path asked for and why, not by the file beside it")
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import std.file : mkdir, rmdirRecurse;
    import std.path : buildPath;

    const folder = testFolder("refused");
    scope (exit)
        rmdirRecurse(folder);
    const nowhere = buildPath(folder, "no", "a.bin"), taken = buildPath(folder, "taken");
    mkdir(taken); // a folder stands in its place
    foreach (path; [nowhere, taken])
    {
        string told;
        try
            writeWhole(path, (scope write) { write([1]); });
        catch (WriteRefused e)
            told = e.msg;
        assert(told.startsWith(path ~ ": ") && told.length > path.length + 2 && !told.canFind(".part"), told);
    }
    assert(filesOf(folder) == ["taken"]);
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

@("writeWhole: a link to a file stays, the file it leads to is written; the one there keeps its mode, a read-only one is refused")
unittest
{
    version (Posix)
    {
        import std.conv : octal;
        import std.file : exists, getAttributes, isSymlink, mkdir, read, rmdirRecurse, setAttributes, symlink, write;
        import std.path : buildPath;

        const folder = testFolder("through");
        scope (exit)
            rmdirRecurse(folder);
        const shared_ = buildPath(folder, "shared");
        mkdir(shared_);
        const file = buildPath(shared_, "common.dlf"), link = buildPath(folder, "common.dlf");
        const chain = buildPath(folder, "chain.dlf");
        symlink("shared/common.dlf", link); // from the folder of the link, not from the current one
        symlink(link, chain);

        writeWhole(chain, (scope write) { write([1]); });
        assert(isSymlink(link) && isSymlink(chain) && (cast(const(ubyte)[]) read(file)) == [1], "of a file not made yet");

        setAttributes(file, octal!664);
        writeWhole(link, (scope write) { write([2]); });
        assert(isSymlink(link) && (cast(const(ubyte)[]) read(file)) == [2]);
        assert((getAttributes(file) & octal!777) == octal!664, "its mode, whatever the umask");
        assert(filesOf(shared_) == ["common.dlf"]);

        setAttributes(file, octal!444);
        bool thrown;
        try
            writeWhole(link, (scope write) { write([3]); });
        catch (Exception)
            thrown = true;
        import core.sys.posix.unistd : geteuid;

        if (geteuid() != 0) // to whom any file is writable
            assert(thrown && (cast(const(ubyte)[]) read(file)) == [2] && filesOf(shared_) == ["common.dlf"]);

        const round = buildPath(folder, "round");
        symlink(round, round);
        thrown = false;
        try
            writeWhole(round, (scope write) { write([4]); });
        catch (Exception)
            thrown = true;
        assert(thrown && isSymlink(round), "a link to itself leads to no file");
    }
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
