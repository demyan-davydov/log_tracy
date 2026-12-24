//! The copies of the files sent in logs that the programs of a server open as logs (a program's log.openAttachment),
//! written to disk: AttachmentFiles, a folder under the folder of its process
//! (`<temp>/log-tracy-attachments-<uid>/<pid>/<n>`), where each copy is written whole or not at all, its owner's only
//! (utils/whole_file) under a name of its own fit for any system (fileNameOf; attachedName reads it back). A copy goes with
//! its log unless a finding names it or a tab still shows it (mcp/logs, closerOf); isCopy tells one by its folder; what is left goes at the end of the one that made
//! AttachmentFiles (newAttachmentFiles), who calls removeAll then: the owner of the findings, the window over a restart
//! of its server. The root is the user's alone (ownRoot): a shared temp folder (Linux's /tmp) shows the logs to no
//! other user, and a folder or link put there by another is refused. sweepAttachmentFolders removes, at a
//! start, the folders of processes no longer running (utils/process_alive): those of a live process are its own.
//! Its methods may be called on any thread.
module mcp.attachment_files;

import domain.attachments : Attachment;

//! The folder that holds the folders of the processes of this user: on Posix one of each user, the temp folder may
//! be shared (Windows: the temp folder is the user's)
string attachmentsRoot()
{
    import std.file : tempDir;
    import std.path : buildPath;

    version (Posix)
    {
        import core.sys.posix.unistd : getuid;
        import std.conv : to;

        return buildPath(tempDir, "log-tracy-attachments-" ~ getuid.to!string);
    }
    else
        return buildPath(tempDir, "log-tracy-attachments");
}

//! @brief Makes the folder `root` the user's alone: made 0700 if there is none, else a folder (not a link) the user
//! owns, made 0700. Windows: made if there is none (the temp folder's access rules apply)
//! @throws FileException if it is not a folder of this user's, or can't be made
void ownRoot(string root)
{
    import std.file : exists, FileException, mkdirRecurse;

    version (Posix)
    {
        import core.stdc.errno : EEXIST, errno;
        import core.sys.posix.sys.stat : chmod, lstat, mkdir, S_IFDIR, S_IFMT, stat_t;
        import core.sys.posix.unistd : getuid;
        import std.path : dirName;
        import std.string : toStringz;

        mkdirRecurse(dirName(root));
        if (mkdir(root.toStringz, octal700) != 0 && errno != EEXIST)
            throw new FileException(root, "can't be made");
        stat_t st;
        if (lstat(root.toStringz, &st) != 0 || (st.st_mode & S_IFMT) != S_IFDIR || st.st_uid != getuid)
            throw new FileException(root, "not a folder of this user's: the files sent in logs aren't written there");
        if ((st.st_mode & octal777) != octal700 && chmod(root.toStringz, octal700) != 0)
            throw new FileException(root, "can't be made the user's alone");
    }
    else
        mkdirRecurse(root);
}

version (Posix)
{
    private enum uint octal700 = 448, octal777 = 511;
}

//! @returns a folder of its own for the copies of this process, whose maker calls removeAll at its end; the folders left by
//!   processes that ended badly are removed first
AttachmentFiles newAttachmentFiles()
{
    import core.atomic : atomicFetchAdd;
    import std.process : thisProcessID;

    const root = attachmentsRoot();
    sweepAttachmentFolders(root, thisProcessID);
    return new AttachmentFiles(root, thisProcessID, atomicFetchAdd(foldersMade, 1));
}

// The folders newAttachmentFiles gave in this process: the number of the next one
private shared size_t foldersMade;

//! The copies of the files sent in logs of the owner of a server
final class AttachmentFiles
{
    private string _root, _folder;
    private string _realRoot; // the root with the links on the way to it resolved: another spelling of the path of a copy
    private shared size_t _written; // files written: the number in the name of the next

    //! @param root - the folder of the folders of the processes (attachmentsRoot)
    //! @param pid - this process
    //! @param number - of the folder, one of its own in the process
    this(string root, int pid, size_t number)
    {
        import std.conv : to;
        import std.path : buildPath;
        import utils.real_path : realPath;

        _root = root;
        _realRoot = realPath(root);
        _folder = buildPath(root, pid.to!string, number.to!string);
    }

    //! @returns the folder of the copies (made at the first one)
    string folder() const pure nothrow @nogc @safe
    {
        return _folder;
    }

    //! @returns whether `path` is of a copy of a file sent in a log, of this process or another of the user: told by its
    //!   folder, as the root is spelled or with the links on the way to it resolved, the disk not looked at (so of a copy
    //!   removed too)
    bool isCopy(string path) const
    {
        return isUnder(path, _root) || isUnder(path, _realRoot);
    }

    //! @returns the paths the copy at `path` (as write gave it) may be opened by: that one, and the one with the links on
    //!   the way to the root resolved (a file dialog may give it), if it is another
    string[] spellings(string path) const
    {
        import std.algorithm.searching : startsWith;

        return _realRoot == _root || !path.startsWith(_root) ? [path] : [path, _realRoot ~ path[_root.length .. $]];
    }

    // Whether `path` is of a file somewhere in the folder `root`
    private static bool isUnder(string path, string root)
    {
        import log_core.stream_address : sourceKey;
        import std.path : filenameCmp, isDirSeparator;

        const folder = sourceKey(root), of = sourceKey(path);
        return of.length > folder.length && isDirSeparator(of[folder.length])
            && filenameCmp(of[0 .. folder.length], folder) == 0;
    }

    //! @brief Writes the file `a` whole or not at all, its owner's only, with the bytes `fill` gives (it may throw to
    //! stop: nothing is left then), in the folder under a name of its own: `<n>-<its name>`
    //! (fileNameOf); the root made the user's alone first (ownRoot)
    //! @returns its path
    //! Throws what `fill` throws, WriteRefused (utils/whole_file) if it can't be written, FileException / ErrnoException if
    //! its folder can't be made or the root is not the user's
    string write(in Attachment a, scope void delegate(scope void delegate(const(ubyte)[] bytes) write) fill)
    {
        import core.atomic : atomicFetchAdd;
        import std.conv : to;
        import std.file : mkdirRecurse;
        import std.path : buildPath;
        import utils.whole_file : writeWholeOwnerOnly;

        ownRoot(_root);
        mkdirRecurse(_folder);
        const path = buildPath(_folder, atomicFetchAdd(_written, 1).to!string ~ "-" ~ fileNameOf(a));
        writeWholeOwnerOnly(path, fill);
        return path;
    }

    //! @brief Removes the file `path`, whatever it is: the caller knows it for a copy that write gave. One that can't be
    //! removed (still open on Windows) stays for removeAll or a later sweep
    void remove(string path) nothrow
    {
        import std.file : exists, stdRemove = remove;

        try
            if (exists(path))
                stdRemove(path);
        catch (Exception)
        {
        }
    }

    //! @brief Removes the folder and every copy left in it, those findings name too: the end of its owner. A copy that
    //! can't be removed (still open on Windows) stays, with the folder, for a later sweep; the others go
    void removeAll() nothrow
    {
        import std.array : array;
        import std.file : dirEntries, exists, rmdir, SpanMode;

        try
        {
            if (!exists(_folder))
                return;
            foreach (entry; dirEntries(_folder, SpanMode.shallow).array)
                remove(entry.name);
            rmdir(_folder);
        }
        catch (Exception)
        {
        }
    }
}

//! @brief Removes the folders in `root` of processes that no longer run (left by one that ended badly); the
//! folders of a process that runs, this one's (`self`) too, stay
void sweepAttachmentFolders(string root, int self) nothrow
{
    import std.conv : to;
    import std.file : dirEntries, exists, rmdirRecurse, SpanMode;
    import std.path : baseName;
    import utils.process_alive : processAlive;

    try
    {
        if (!exists(root))
            return;
        ownRoot(root); // not the user's: not touched
        foreach (entry; dirEntries(root, SpanMode.shallow))
        {
            int pid;
            try
                pid = baseName(entry.name).to!int;
            catch (Exception)
                continue; // not a folder of a process
            if (pid == self || processAlive(pid))
                continue;
            try
                rmdirRecurse(entry.name);
            catch (Exception)
            {
            }
        }
    }
    catch (Exception)
    {
    }
}

//! @returns the name of a file the log gave (a path maybe, of any system), fit for a file
//!   of any system: its last part, the characters a file name can't have replaced by `_`,
//!   no dot or space at its end, a device name of Windows behind `_`, maxNameBytes at most;
//!   `attachment-<id>` if nothing is left
string fileNameOf(in Attachment a)
{
    import std.format : format;
    import std.string : strip;

    size_t from = a.name.length;
    while (from > 0 && a.name[from - 1] != '/' && a.name[from - 1] != '\\')
        --from;
    char[] name = a.name[from .. $].dup;
    foreach (ref c; name)
        if (c < ' ' || c == 0x7F || c == '<' || c == '>' || c == ':' || c == '"' || c == '|' || c == '?' || c == '*')
            c = '_';
    // Windows: no dot or space at the end, no device name (CON, NUL, COM1, ...) before a dot
    while (name.length && (name[$ - 1] == '.' || name[$ - 1] == ' '))
        name = name[0 .. $ - 1];
    if (name.strip.length == 0)
        return format!"attachment-%s"(a.id);
    if (isDeviceName(name))
        name = "_" ~ name;
    return shortened(name);
}

//! The longest name fileNameOf gives, in bytes: with the `<n>-` before it and the `.<random>.part` of its writing
//! (utils/whole_file) it stays under the 255 a file name of any system may have
enum size_t maxNameBytes = 200;

// `name` cut to maxNameBytes, its extension kept (a short one), not inside a character of UTF-8
private string shortened(const(char)[] name)
{
    import std.string : lastIndexOf;

    if (name.length <= maxNameBytes)
        return name.idup;
    const dot = name.lastIndexOf('.');
    const ext = dot > 0 && name.length - dot <= 16 ? name[dot .. $] : null;
    size_t end = maxNameBytes - ext.length;
    while (end > 0 && (name[end] & 0xC0) == 0x80) // a byte inside a character: cut before it
        --end;
    return (name[0 .. end] ~ ext).idup;
}

// The name is one Windows keeps for a device whatever its extension: `nul`, `COM1.txt`
private bool isDeviceName(const(char)[] name) pure @safe
{
    import std.algorithm.searching : canFind, countUntil;
    import std.uni : toUpper;

    static immutable devices = ["CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7",
        "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"];
    const dot = name.countUntil('.');
    return devices.canFind(toUpper(dot < 0 ? name : name[0 .. dot]));
}

//! @returns the name the copy of a file sent in a log was written under, without its `<n>-`:
//!   the name the file had as fileNameOf made it fit for a file of this system when the copy was written, so not
//!   always that name
string attachedName(string path) pure @safe
{
    import std.path : baseName;
    import std.string : indexOf;

    const name = baseName(path);
    const dash = name.indexOf('-');
    return dash < 0 ? name : name[dash + 1 .. $];
}

version (unittest)
{
    // A folder of its own for a test, empty
    private string testRoot(string name)
    {
        import std.conv : to;
        import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;

        const root = buildPath(tempDir, "attachment_files_" ~ name ~ "_" ~ thisProcessID.to!string);
        if (exists(root))
            rmdirRecurse(root);
        mkdirRecurse(root);
        return root;
    }
}

@("AttachmentFiles: a file written whole in the folder, named after it; removed; the folder at the end")
unittest
{
    import std.algorithm.searching : endsWith;
    import std.file : exists, read, rmdirRecurse;
    import std.path : buildPath, dirName;

    const root = testRoot("write");
    scope (exit)
        rmdirRecurse(root);
    auto files = new AttachmentFiles(root, 42, 3);
    assert(files.folder == buildPath(root, "42", "3"));
    Attachment a;
    a.name = "/var/log/inner.dlt";
    const first = files.write(a, (scope write) { write([1, 2]); write([3]); });
    assert(cast(const(ubyte)[]) read(first) == [1, 2, 3] && dirName(first) == files.folder);
    assert(first.endsWith("0-inner.dlt"), first);
    const second = files.write(a, (scope write) { write([4]); });
    assert(second.endsWith("1-inner.dlt") && second != first, "each file a name of its own");

    files.remove(first);
    assert(!exists(first) && exists(second));
    files.remove(first); // gone already: nothing to do
    files.removeAll();
    assert(!exists(files.folder));
}

@("newAttachmentFiles: each a folder of its own in the process")
unittest
{
    import std.file : exists;
    import std.path : dirName;

    auto one = newAttachmentFiles(), two = newAttachmentFiles();
    scope (exit)
    {
        one.removeAll();
        two.removeAll();
    }
    assert(one.folder != two.folder && dirName(one.folder) == dirName(two.folder));
    Attachment a;
    a.name = "a.dlt";
    const first = one.write(a, (scope write) { write([1]); }), second = two.write(a, (scope write) { write([2]); });
    one.removeAll();
    assert(!exists(first) && exists(second), "the copies of the other stay");
}

@("AttachmentFiles.isCopy: a path in the folder of the copies, of any process; not one beside it, nor a stream")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : buildPath;

    const folder = testRoot("is_copy"), root = buildPath(folder, "root");
    scope (exit)
        rmdirRecurse(folder);
    auto files = new AttachmentFiles(root, 42, 1);
    foreach (path; [buildPath(files.folder, "0-a.dlt"), buildPath(root, "43", "7", "0-a.dlt"),
            buildPath(root, "42", ".", "x", "..", "1", "0-a.dlt")])
        assert(files.isCopy(path), path);
    foreach (path; [root, root ~ "-other/0-a.dlt", buildPath(root, "..", "0-a.dlt"), "/logs/a.dlt", "",
            "tcp://127.0.0.1:3490"])
        assert(!files.isCopy(path), path);
}

version (Posix)
@("AttachmentFiles.isCopy: a path that reaches the folder of the copies past a link is of a copy too")
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, symlink;
    import std.path : buildPath;
    import utils.real_path : realPath;

    const folder = realPath(testRoot("is_copy_link"));
    scope (exit)
        rmdirRecurse(folder);
    mkdirRecurse(buildPath(folder, "real"));
    symlink(buildPath(folder, "real"), buildPath(folder, "link"));
    auto files = new AttachmentFiles(buildPath(folder, "link", "root"), 42, 1);
    const copy = buildPath(files.folder, "0-a.dlt"), other = buildPath(folder, "real", "root", "42", "1", "0-a.dlt");
    assert(files.isCopy(copy) && files.isCopy(other));
    assert(files.spellings(copy) == [copy, other]);
    assert(!files.isCopy(buildPath(folder, "real", "a.dlt")));
}

@("AttachmentFiles.removeAll: what can't be removed doesn't keep the others")
unittest
{
    import std.file : exists, mkdir, rmdirRecurse, write;
    import std.path : buildPath;

    const root = testRoot("remove_all");
    scope (exit)
        rmdirRecurse(root);
    auto files = new AttachmentFiles(root, 42, 1);
    Attachment a;
    a.name = "a.dlt";
    string[] copies;
    foreach (i; 0 .. 5)
    {
        copies ~= files.write(a, (scope write) { write([1]); });
        const folder = buildPath(files.folder, "folder" ~ cast(char)('0' + i)); // with a file: remove refuses it anywhere
        mkdir(folder);
        write(buildPath(folder, "a"), "x");
    }
    files.removeAll();
    foreach (copy; copies)
        assert(!exists(copy), copy);
    assert(exists(files.folder));
}

@("AttachmentFiles: a writing stopped leaves no file, nor a .part")
unittest
{
    import std.exception : collectException;
    import std.file : dirEntries, exists, rmdirRecurse, SpanMode;
    import std.range : walkLength;

    const root = testRoot("stop");
    scope (exit)
        rmdirRecurse(root);
    auto files = new AttachmentFiles(root, 42, 1);
    Attachment a;
    a.name = "a.bin";
    assert(collectException(files.write(a, (scope write) {
        write([1, 2, 3]);
        throw new Exception("stopped");
    })) !is null);
    assert(!exists(files.folder) || dirEntries(files.folder, SpanMode.shallow).walkLength == 0);
}

version (Posix) // a process that ends at once: `true`
@("sweepAttachmentFolders: the folders of processes gone, not of one running nor this one's")
unittest
{
    import std.conv : to;
    import std.file : exists, mkdirRecurse, rmdirRecurse, write;
    import std.path : buildPath;
    import std.process : spawnProcess, thisProcessID, wait;

    const root = testRoot("sweep");
    scope (exit)
        rmdirRecurse(root);
    // A process that ran and ended: its id is of none now
    auto ended = spawnProcess(["true"]);
    const gone = ended.processID;
    wait(ended);
    const self = thisProcessID;
    foreach (pid; [gone, self])
    {
        mkdirRecurse(buildPath(root, pid.to!string, "1"));
        write(buildPath(root, pid.to!string, "1", "0-a.dlt"), "x");
    }
    mkdirRecurse(buildPath(root, "not-a-pid"));
    sweepAttachmentFolders(root, self);
    assert(!exists(buildPath(root, gone.to!string)), "a process gone");
    assert(exists(buildPath(root, self.to!string, "1", "0-a.dlt")), "this one's");
    assert(exists(buildPath(root, "not-a-pid")), "not of a process: not touched");
    sweepAttachmentFolders(buildPath(root, "none"), self); // no folder: nothing
}

version (Posix)
@("AttachmentFiles: the folder of the user's only (0700, a folder of its own), its files 0600; a root not its own refused")
unittest
{
    import core.sys.posix.unistd : getuid;
    import std.algorithm.searching : canFind, endsWith;
    import std.conv : octal, to;
    import std.exception : collectException;
    import std.file : dirEntries, exists, FileException, getAttributes, mkdir, rmdirRecurse, setAttributes, SpanMode,
        symlink;
    import std.path : baseName, buildPath;
    import std.range : walkLength;

    assert(baseName(attachmentsRoot).endsWith("-" ~ getuid.to!string), "a root of each user: " ~ attachmentsRoot);

    const test = testRoot("private");
    scope (exit)
        rmdirRecurse(test);
    const root = buildPath(test, "root");
    mkdir(root);
    setAttributes(root, octal!755); // made by an older build: made the user's alone
    auto files = new AttachmentFiles(root, 42, 1);
    Attachment a;
    a.name = "inner.dlt";
    const path = files.write(a, (scope write) { write([1]); });
    assert((getAttributes(root) & octal!777) == octal!700, "the root: its owner's only");
    assert((getAttributes(path) & octal!777) == octal!600, "a file: its owner's only");

    // A link put in its place: its files would go where the link says
    const elsewhere = buildPath(test, "elsewhere");
    mkdir(elsewhere);
    const linked = buildPath(test, "linked");
    symlink(elsewhere, linked);
    auto refused = new AttachmentFiles(linked, 42, 1);
    const e = collectException!FileException(refused.write(a, (scope write) { write([1]); }));
    assert(e !is null && e.msg.canFind("not a folder of this user's"), e is null ? "none" : e.msg);
    assert(dirEntries(elsewhere, SpanMode.shallow).walkLength == 0, "nothing written there");
    sweepAttachmentFolders(linked, 1); // nor swept
}

@("fileNameOf: a long name cut to a length any system takes, its extension kept, not inside a character")
unittest
{
    import std.algorithm.searching : endsWith;
    import std.array : replicate;
    import std.utf : validate;

    Attachment a;
    a.name = "dir/" ~ "é".replicate(200) ~ ".dlt";
    const name = fileNameOf(a);
    assert(name.length <= maxNameBytes && name.endsWith(".dlt"), name);
    validate(name);
    a.name = "a".replicate(400);
    assert(fileNameOf(a).length == maxNameBytes);
}

@("fileNameOf: the last part of the name of any system, characters a file can't have replaced")
unittest
{
    Attachment a;
    a.id = 4;
    a.name = "/var/log/trace.tar.lz4";
    assert(fileNameOf(a) == "trace.tar.lz4");
    a.name = `C:\dumps\core.1`;
    assert(fileNameOf(a) == "core.1");
    a.name = "a:b*c?.txt";
    assert(fileNameOf(a) == "a_b_c_.txt");
    a.name = "";
    assert(fileNameOf(a) == "attachment-4");
    a.name = "/tmp/..";
    assert(fileNameOf(a) == "attachment-4");
    a.name = "x\n";
    assert(fileNameOf(a) == "x_");
    a.name = "nul";
    assert(fileNameOf(a) == "_nul", "a device name of Windows");
    a.name = "/tmp/Com1.txt";
    assert(fileNameOf(a) == "_Com1.txt");
    a.name = "report. .";
    assert(fileNameOf(a) == "report", "no dot or space at the end");
    a.name = "console.log";
    assert(fileNameOf(a) == "console.log");
}
