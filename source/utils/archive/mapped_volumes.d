//! MappedVolumes: the files of an archive mapped, each volume of it (utils.archive.volumes) or the one
//! file it is, read as one (VolumeSet), and shared by all that read the archive at once. What opens an
//! archive by its path maps it with. Sciter-free.
module utils.archive.mapped_volumes;

import utils.archive.stream : ArchiveException;
import utils.archive.volume_set : VolumeSet;
import core.sync.mutex : Mutex;
import utils.mapped_file : MappedFile;

//! The most volumes of an archive mapped: each takes a range of the table of the guard against a
//! disk gone (utils.mapped_file), which all the open logs share
enum size_t maxVolumes = 256;

//! The volumes of an archive mapped, in their order; one if it has none. Those of an archive read by
//! several at once (its listing, the files of it being unpacked) are mapped once, shared by them
struct MappedVolumes
{
    private Mapping _mapping;

    @disable this(this);

    //! @brief Maps the archive the file at `path` is: every volume of it, whichever `path` is; or takes
    //! the mapping of it another holds
    //! @throws ArchiveException if one of its volumes is missing (by its name), or there are more than
    //! maxVolumes; Exception if one can't be mapped (UiTextException if the guard has no room left)
    this(string path)
    {
        import std.path : baseName;
        import utils.archive.volumes : volumesOf;
        import utils.ui_text : uiText;

        const volumes = volumesOf(path);
        if (volumes.missing.length)
            throw new ArchiveException(uiText("the volume {name} of the archive is missing", "name",
                baseName(volumes.missing)));
        const paths = volumes.any ? volumes.paths : [path];
        if (paths.length > maxVolumes)
            throw new ArchiveException(uiText(
                "the archive has more than {count} volumes: unpack it, or join its volumes into one archive",
                "count", maxVolumes));
        _mapping = take(paths);
    }

    //! The bytes of all of them, one after another
    ref const(VolumeSet) set() const return => _mapping is null ? g_none : _mapping.set;

    //! The bytes of the first: where the kind of the archive is told
    const(ubyte)[] first() const => _mapping is null ? null : _mapping.files[0].data;

    //! Whether the disk of one of them is gone: what was read of it was zeros (MappedFile.lost)
    bool lost() const nothrow @nogc
    {
        if (_mapping !is null)
            foreach (ref file; _mapping.files)
                if (file.lost)
                    return true;
        return false;
    }

    //! Lets them go: unmapped once no one else holds them. Idempotent
    void close() nothrow
    {
        if (_mapping is null)
            return;
        release(_mapping);
        _mapping = null;
    }
}

//! The volumes of an archive mapped, and how many MappedVolumes hold them
private final class Mapping
{
    string key; // the volumes, by their paths and the files they are (keyOf): another set of them is mapped anew
    MappedFile[] files;
    VolumeSet set;
    size_t holders;
}

private __gshared Mapping[string] g_mappings; // by their key
private __gshared Mutex g_lock; // of g_mappings and the holders of each
private __gshared VolumeSet g_none; // the set of none mapped

shared static this()
{
    g_lock = new Mutex;
}

//! The mapping of the volumes at `paths`, held once more: the one held already, if they are still the
//! files it mapped; else a new one (those that hold the old one read the archive as it was)
private Mapping take(const string[] paths)
{
    const key = keyOf(paths);
    g_lock.lock();
    scope (exit)
        g_lock.unlock();
    if (auto held = key in g_mappings)
    {
        ++held.holders;
        return *held;
    }
    auto mapping = new Mapping;
    mapping.key = key;
    mapping.files = new MappedFile[paths.length];
    scope (failure)
        foreach (ref file; mapping.files)
            file.close();
    auto bytes = new const(ubyte)[][paths.length];
    foreach (i, p; paths)
    {
        mapping.files[i] = MappedFile.fixed(p); // no room nor descriptor each: there may be hundreds
        bytes[i] = mapping.files[i].data;
    }
    mapping.set = VolumeSet(bytes);
    mapping.holders = 1;
    g_mappings[key] = mapping;
    return mapping;
}

//! @brief The key of the volumes at `paths` mapped: each by its path, and the file it is now (where it
//! is on the disk, its size, when it was written), so that a file replaced under a path is mapped anew
//! @throws FileException if one of them is not there
private string keyOf(const string[] paths)
{
    import std.array : appender;
    import std.file : DirEntry;
    import std.format : formattedWrite;
    import std.path : absolutePath;

    auto key = appender!string;
    foreach (path; paths)
    {
        auto entry = DirEntry(path);
        key ~= absolutePath(path);
        version (Posix)
            key.formattedWrite!"\t%s:%s"(entry.statBuf.st_dev, entry.statBuf.st_ino);
        key.formattedWrite!"\t%s\t%s\n"(entry.size, entry.timeLastModified.stdTime);
    }
    return key[];
}

//! `mapping` held once less: unmapped when no one holds it
private void release(Mapping mapping) nothrow
{
    g_lock.lock_nothrow();
    scope (exit)
        g_lock.unlock_nothrow();
    if (--mapping.holders)
        return;
    g_mappings.remove(mapping.key);
    foreach (ref file; mapping.files)
        file.close();
}

version (unittest)
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
}

@("MappedVolumes: every volume of an archive, whichever is opened, in their order")
unittest
{
    const folder = testFolder("mapped_volumes_set");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.log.gz.001"), "abc");
    write(buildPath(folder, "a.log.gz.002"), "de");
    write(buildPath(folder, "a.log.gz.003"), "f");
    auto volumes = MappedVolumes(buildPath(folder, "a.log.gz.003"));
    scope (exit)
        volumes.close();
    assert(volumes.set.count == 3 && volumes.set.length == 6);
    assert(volumes.set.bytesAt(0, 6) == "abcdef");
    assert(volumes.first == "abc");
    assert(!volumes.lost);
    volumes.close();
    volumes.close();
}

@("MappedVolumes: a file of no volume is one")
unittest
{
    const folder = testFolder("mapped_volumes_one");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.zip"), "abc");
    auto volumes = MappedVolumes(buildPath(folder, "a.zip"));
    scope (exit)
        volumes.close();
    assert(volumes.set.count == 1 && volumes.first == "abc");
}

@("MappedVolumes: more volumes than maxVolumes, an ArchiveException that tells the most")
unittest
{
    import std.exception : collectException;
    import std.format : format;
    import utils.ui_text : uiText;

    const folder = testFolder("mapped_volumes_too_many");
    scope (exit)
        rmdirRecurse(folder);
    foreach (i; 0 .. maxVolumes + 1)
        write(buildPath(folder, format("a.log.gz.%03d", i + 1)), "x");
    auto e = collectException!ArchiveException(MappedVolumes(buildPath(folder, "a.log.gz.001")));
    assert(e !is null && e.text == uiText("the archive has more than {count} volumes: unpack it, or join its volumes into one archive",
        "count", maxVolumes),
        e is null ? "none" : e.text.text);
}

@("MappedVolumes: a volume missing, an ArchiveException that names it")
unittest
{
    import std.exception : collectException;
    import utils.ui_text : uiText;

    const folder = testFolder("mapped_volumes_missing");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.tar.001"), "abc");
    write(buildPath(folder, "a.tar.003"), "abc");
    auto e = collectException!ArchiveException(MappedVolumes(buildPath(folder, "a.tar.001")));
    assert(e !is null && e.text == uiText("the volume {name} of the archive is missing", "name", "a.tar.002"),
        e is null ? "none" : e.text.text);
}

@("MappedVolumes: an archive mapped twice at once is mapped once, kept until the last lets it go")
unittest
{
    const folder = testFolder("mapped_volumes_shared");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.log.gz.001"), "abc");
    write(buildPath(folder, "a.log.gz.002"), "de");
    auto one = MappedVolumes(buildPath(folder, "a.log.gz.001"));
    scope (exit)
        one.close();
    auto two = MappedVolumes(buildPath(folder, "a.log.gz.002"));
    scope (exit)
        two.close();
    assert(one.first.ptr is two.first.ptr, "the same mapping: its slots of the guard taken once");
    one.close();
    assert(two.set.bytesAt(0, 5) == "abcde" && two.first == "abc");
    two.close();
    assert(two.set.count == 0 && two.first is null);
}

// Windows keeps a file mapped from being replaced: there is nothing to test
version (Posix) @("MappedVolumes: a volume replaced while its archive is held, the archive opened again is mapped anew")
unittest
{
    import std.file : rename;

    const folder = testFolder("mapped_volumes_replaced");
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "a.log.gz.001"), "abc");
    write(buildPath(folder, "a.log.gz.002"), "de");
    auto old = MappedVolumes(buildPath(folder, "a.log.gz.001"));
    scope (exit)
        old.close();
    write(buildPath(folder, "new"), "xyz"); // of the same size: only the file itself tells it apart
    rename(buildPath(folder, "new"), buildPath(folder, "a.log.gz.001"));
    auto again = MappedVolumes(buildPath(folder, "a.log.gz.001"));
    scope (exit)
        again.close();
    assert(again.first == "xyz", "mapped anew, not the mapping held");
    assert(old.first == "abc", "the one held reads the archive as it was");
}
