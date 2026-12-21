//! AnonFile: a temporary file nobody can open by a name, gone as soon as it is closed (or its
//! process ends, for whatever reason).
module utils.anon_file;

import utils.mapped_file : FileHandle;

version (Posix)
    private enum FileHandle invalidHandle = -1;
else version (Windows)
{
    import core.sys.windows.windows : INVALID_HANDLE_VALUE;

    private enum FileHandle invalidHandle = INVALID_HANDLE_VALUE;

    // Not in druntime (winioctl.h)
    private enum uint fsctlSetSparse = 0x000900C4;
    private enum uint fsctlSetZeroData = 0x000980C8;
}
else
    static assert(0, "AnonFile: unsupported platform");

version (Posix)
{
    // Not in druntime for macOS (sys/fcntl.h of the SDK)
    version (OSX)
        private enum O_CLOEXEC = 0x0100_0000;
    else
        private import core.sys.posix.fcntl : O_CLOEXEC;

    // Not in druntime: mkstemp with flags (libc of Linux and macOS)
    private extern (C) int mkostemp(char* name, int flags) nothrow @nogc;

    version (OSX)
    {
        // Not in druntime (sys/fcntl.h of macOS): a hole in a file, whole blocks
        private enum F_PUNCHHOLE = 99;

        private struct PunchHole
        {
            uint flags;
            uint reserved;
            long offset;
            long length;
        }
    }
    else version (linux)
    {
        // Not in druntime for every libc (fcntl.h, linux/falloc.h)
        private extern (C) int fallocate(int fd, int mode, long offset, long length) nothrow @nogc;
        private enum FALLOC_FL_KEEP_SIZE = 0x01;
        private enum FALLOC_FL_PUNCH_HOLE = 0x02;
    }

    private string systemError(int code) nothrow
    {
        import core.stdc.string : strerror;
        import std.string : fromStringz;

        return strerror(code).fromStringz.idup;
    }
}

//! A temporary file that can't be made: the folder and what the system says, each by itself (a
//! text for the user is made of them)
class AnonFileException : Exception
{
    string folder;
    string reason;

    this(string folder, string reason) pure nothrow @safe
    {
        super("Can't make a temporary file in " ~ folder ~ ": " ~ reason);
        this.folder = folder;
        this.reason = reason;
    }
}

//! @brief A file made in a folder and not to be found there: on Posix its name is removed at
//! once (the file lives while a descriptor of it is open), on Windows it is deleted when the last
//! handle is closed (FILE_FLAG_DELETE_ON_CLOSE). Nothing is left behind after a crash or a kill.
//! Written at given offsets, so that whoever maps it (MappedFile.of) and the writer don't
//! share a position. Not copyable: it owns the handle
struct AnonFile
{
    private FileHandle _handle = invalidHandle;
    private ulong _released; // the bytes before it are a hole (release)
    version (Windows)
        private bool _sparse; // made sparse: release makes holes

    @disable this(this);

    ~this() nothrow @nogc
    {
        close();
    }

    //! @param folder - where the file is made: its bytes are of that disk (or memory)
    //! @throws AnonFileException if it can't be made
    void create(string folder)
    {
        assert(!isOpen, "the file is made already");
        version (Posix)
        {
            import core.stdc.errno : errno;
            import core.sys.posix.unistd : posixClose = close, unlink;
            import std.path : buildPath;

            // O_EXCL and 0600 of mkostemp: nobody else can have made it or read it. Closed on exec
            // from the start: a program started meanwhile doesn't get it and keep its bytes
            auto name = (buildPath(folder, "log_tracy-XXXXXX") ~ '\0').dup;
            const fd = mkostemp(name.ptr, O_CLOEXEC);
            if (fd == -1)
                throw new AnonFileException(folder, systemError(errno));
            // The file lives while the descriptor is open; with its name it would stay for ever
            if (unlink(name.ptr) != 0)
            {
                const reason = errno;
                posixClose(fd);
                throw new AnonFileException(folder, systemError(reason));
            }
            _handle = fd;
        }
        else version (Windows)
        {
            import core.atomic : atomicOp;
            import core.sys.windows.windows;
            import std.conv : to;
            import std.path : buildPath;
            import std.process : thisProcessID;
            import std.utf : toUTF16z;
            import std.windows.syserror : sysErrorString;

            static shared size_t number;
            // CREATE_NEW: a name taken is another file, not ours; DELETE_ON_CLOSE needs DELETE and
            // that every later handle shares delete. TEMPORARY: kept in the cache of the disk
            foreach (_; 0 .. 8)
            {
                const name = buildPath(folder, "log_tracy-" ~ thisProcessID.to!string ~ "-"
                    ~ GetTickCount().to!string ~ "-" ~ atomicOp!"+="(number, 1).to!string ~ ".tmp");
                auto handle = CreateFileW(name.toUTF16z, GENERIC_READ | GENERIC_WRITE | DELETE,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, CREATE_NEW,
                    FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, null);
                if (handle != INVALID_HANDLE_VALUE)
                {
                    _handle = handle;
                    // Sparse, so that release() gives its disk back; a file system without
                    // sparse files (FAT) keeps every byte
                    DWORD returned;
                    _sparse = DeviceIoControl(handle, fsctlSetSparse, null, 0, null, 0, &returned, null) != 0;
                    return;
                }
                const code = GetLastError(); // before anything else may change it
                if (code != ERROR_FILE_EXISTS)
                    throw new AnonFileException(folder, sysErrorString(code));
            }
            throw new AnonFileException(folder, sysErrorString(ERROR_FILE_EXISTS));
        }
    }

    bool isOpen() const pure nothrow @nogc
    {
        return _handle != invalidHandle;
    }

    //! The descriptor or handle of the file, still the file's own: MappedFile.of takes a copy
    FileHandle handle() pure nothrow @nogc
    {
        return _handle;
    }

    //! Writes all of `data` at `offset`
    //! @throws Exception if the write fails (the disk is full)
    void writeAt(ulong offset, const(ubyte)[] data)
    {
        assert(isOpen, "the file is closed");
        version (Posix)
        {
            import core.stdc.errno : EINTR, errno;
            import core.sys.posix.unistd : pwrite;
            import std.exception : errnoEnforce;

            while (data.length)
            {
                const n = pwrite(_handle, data.ptr, data.length, cast(long) offset);
                if (n < 0 && errno == EINTR)
                    continue;
                errnoEnforce(n > 0, "Can't write the temporary file");
                data = data[n .. $];
                offset += n;
            }
        }
        else version (Windows)
        {
            import core.sys.windows.windows;
            import std.exception : enforce;
            import std.windows.syserror : sysErrorString;

            while (data.length)
            {
                OVERLAPPED at;
                at.Offset = cast(DWORD) offset;
                at.OffsetHigh = cast(DWORD)(offset >> 32);
                const want = cast(DWORD)(data.length < (1u << 30) ? data.length : (1u << 30));
                DWORD written;
                enforce(WriteFile(_handle, data.ptr, want, &written, &at) && written > 0,
                    "Can't write the temporary file: " ~ sysErrorString(GetLastError()));
                data = data[written .. $];
                offset += written;
            }
        }
    }

    //! @brief Makes the file `size` bytes long at once, what isn't written yet reading as zeros: a
    //! hole where the file system has them (the file is sparse, see create), so no disk is taken
    //! till written. One that has none may write the zeros (FAT). Not while it is written
    //! @throws Exception if the file system refuses that size (too big for it, the disk full)
    void setSize(ulong size)
    {
        assert(isOpen, "the file is closed");
        version (Posix)
        {
            import core.sys.posix.unistd : ftruncate;
            import std.exception : errnoEnforce;

            errnoEnforce(ftruncate(_handle, cast(long) size) == 0, "Can't set the size of the temporary file");
        }
        else version (Windows)
        {
            import core.sys.windows.windows;
            import std.exception : enforce;
            import std.windows.syserror : sysErrorString;

            // The position moved is of nobody: the file is written at given offsets only
            LARGE_INTEGER at;
            at.QuadPart = cast(long) size;
            enforce(SetFilePointerEx(_handle, at, null, FILE_BEGIN) && SetEndOfFile(_handle),
                "Can't set the size of the temporary file: " ~ sysErrorString(GetLastError()));
        }
    }

    //! @brief Gives the disk of the bytes before `upTo` back: they become a hole of the file (it is
    //! sparse), read as zeros and take no room; the size of the file and the offsets after it
    //! stay. Whole blocks of the file system only (macOS rounds down to them), so a few bytes
    //! before `upTo` may keep theirs. Nobody may need those bytes any more; writes after them may
    //! go on meanwhile on another thread (Posix), on Windows the handle is one: call it where the
    //! file is written.
    //! @return false if the file system can't make holes (FAT, HFS+): the bytes stay
    bool release(ulong upTo) nothrow @nogc
    {
        assert(isOpen, "the file is closed");
        if (upTo <= _released)
            return true;
        version (OSX)
        {
            import core.sys.posix.fcntl : fcntl;
            import core.sys.posix.sys.statvfs : fstatvfs, statvfs_t;

            statvfs_t fs;
            if (fstatvfs(_handle, &fs) != 0 || fs.f_frsize == 0)
                return false;
            upTo -= upTo % fs.f_frsize; // F_PUNCHHOLE takes whole blocks only
            if (upTo <= _released)
                return true;
            auto hole = PunchHole(0, 0, cast(long) _released, cast(long)(upTo - _released));
            if (fcntl(_handle, F_PUNCHHOLE, &hole) != 0)
                return false;
        }
        else version (linux)
        {
            if (fallocate(_handle, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, cast(long) _released,
                    cast(long)(upTo - _released)) != 0)
                return false;
        }
        else version (Windows)
        {
            import core.sys.windows.windows : DeviceIoControl, DWORD, LARGE_INTEGER;

            // A file that isn't sparse would have the zeros written, its disk kept
            if (!_sparse)
                return false;
            static struct FileZeroDataInformation
            {
                LARGE_INTEGER fileOffset;
                LARGE_INTEGER beyondFinalZero;
            }

            FileZeroDataInformation zero;
            zero.fileOffset.QuadPart = cast(long) _released;
            zero.beyondFinalZero.QuadPart = cast(long) upTo;
            DWORD returned;
            if (!DeviceIoControl(_handle, fsctlSetZeroData, &zero, zero.sizeof, null, 0, &returned, null))
                return false;
        }
        else
            return false;
        _released = upTo;
        return true;
    }

    //! Closes it; the file is gone with the last copy of the handle. Idempotent
    void close() nothrow @nogc
    {
        if (!isOpen)
            return;
        version (Posix)
        {
            import core.sys.posix.unistd : posixClose = close;

            posixClose(_handle);
        }
        else version (Windows)
        {
            import core.sys.windows.windows : CloseHandle;

            CloseHandle(_handle);
        }
        _handle = invalidHandle;
    }
}

version (unittest)
{
    import std.conv : to;
    import std.file : dirEntries, exists, mkdirRecurse, rmdirRecurse, SpanMode, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;

    //! A folder of a test only, empty
    string testFolder(string name)
    {
        const folder = buildPath(tempDir(), "log_tracy_anon_" ~ thisProcessID.to!string ~ "_" ~ name);
        if (exists(folder))
            rmdirRecurse(folder);
        mkdirRecurse(folder);
        return folder;
    }

    size_t entriesOf(string folder)
    {
        size_t count;
        foreach (entry; dirEntries(folder, SpanMode.shallow))
            ++count;
        return count;
    }
}

@("AnonFile: made in the folder, written at offsets, read back through a mapping, gone once closed")
unittest
{
    import utils.mapped_file : MappedFile;

    const folder = testFolder("basic");
    scope (exit)
        rmdirRecurse(folder);

    AnonFile file;
    file.create(folder);
    assert(file.isOpen);
    version (Posix)
        assert(entriesOf(folder) == 0, "no name to find it by");

    file.writeAt(0, cast(const(ubyte)[]) "one\n");
    file.writeAt(4, cast(const(ubyte)[]) "two\n");
    auto mapped = MappedFile.of(file.handle);
    assert(cast(const(char)[]) mapped.data == "one\ntwo\n");
    file.writeAt(8, cast(const(ubyte)[]) "three\n");
    mapped.grow();
    assert(cast(const(char)[]) mapped.data == "one\ntwo\nthree\n", "the writer's bytes come through the mapping");

    file.close();
    assert(!file.isOpen);
    file.close(); // idempotent
    assert(cast(const(char)[]) mapped.data == "one\ntwo\nthree\n", "the mapping keeps the file");
    mapped.close();
    assert(entriesOf(folder) == 0, "gone with the last handle");
}

@("AnonFile: two files of one folder are two files, a folder that is not there is refused")
unittest
{
    import std.exception : collectException;
    import utils.mapped_file : MappedFile;

    const folder = testFolder("two");
    scope (exit)
        rmdirRecurse(folder);

    AnonFile a, b;
    a.create(folder);
    b.create(folder);
    a.writeAt(0, cast(const(ubyte)[]) "aaa");
    b.writeAt(0, cast(const(ubyte)[]) "bbbb");
    auto ma = MappedFile.of(a.handle);
    auto mb = MappedFile.of(b.handle);
    assert(cast(const(char)[]) ma.data == "aaa" && cast(const(char)[]) mb.data == "bbbb");

    AnonFile none;
    assert(collectException(none.create(buildPath(folder, "no", "such"))) !is null);
    assert(!none.isOpen);
}

@("AnonFile.release: the head gives its disk back and reads as zeros, the rest stays")
unittest
{
    import utils.mapped_file : MappedFile;

    const folder = testFolder("release");
    scope (exit)
        rmdirRecurse(folder);
    AnonFile file;
    file.create(folder);
    enum size_t mib = 1 << 20;
    auto bytes = new ubyte[4 * mib];
    bytes[] = 0xAB;
    file.writeAt(0, bytes);
    const before = diskBytesOf(file);

    assert(file.release(2 * mib + 100), "the disk of the tests takes holes");
    auto mapped = MappedFile.of(file.handle);
    assert(mapped.data.length == 4 * mib, "the size of the file stays");
    foreach (b; mapped.data[0 .. 2 * mib])
        assert(b == 0, "what was released reads as zeros");
    foreach (b; mapped.data[2 * mib + 100 .. $])
        assert(b == 0xAB, "what follows stays");
    version (Posix)
        assert(diskBytesOf(file) <= before - 2 * mib, "the head gave its disk back");

    file.writeAt(4 * mib, cast(const(ubyte)[]) "more");
    mapped.grow();
    assert(cast(const(char)[]) mapped.data[$ - 4 .. $] == "more", "written after it as before");
    assert(file.release(2 * mib), "released again, up to where it was: nothing more to do");
}

@("AnonFile.setSize: as long at once and no disk taken, a mapping made then shows what is written later to its last byte")
unittest
{
    import utils.mapped_file : MappedFile;

    const folder = testFolder("set_size");
    scope (exit)
        rmdirRecurse(folder);
    AnonFile file;
    file.create(folder);
    // Whole 64K pieces: on Windows a mapping takes them as a view of the file, the rest it reads
    // at once into memory of its own, which wouldn't show what is written after
    enum size_t size = 3 << 16;
    file.setSize(size);
    auto mapped = MappedFile.of(file.handle);
    assert(mapped.data.length == size, "the size set");
    assert(mapped.data[0] == 0 && mapped.data[$ - 1] == 0, "zeros till written");
    version (Posix)
        assert(diskBytesOf(file) < size, "a hole: no disk taken");

    file.writeAt(0, cast(const(ubyte)[]) "first");
    file.writeAt(size - 4, cast(const(ubyte)[]) "last");
    assert(cast(const(char)[]) mapped.data[0 .. 5] == "first", "written after the mapping was made");
    assert(cast(const(char)[]) mapped.data[$ - 4 .. $] == "last", "to its last byte");
    assert(mapped.data.length == size);
}

version (unittest)
{
    //! The bytes the disk gives the file (Posix: its blocks); 0 elsewhere
    ulong diskBytesOf(ref AnonFile file)
    {
        version (Posix)
        {
            import core.sys.posix.sys.stat : fstat, stat_t;

            stat_t st;
            assert(fstat(file.handle, &st) == 0);
            return cast(ulong) st.st_blocks * 512;
        }
        else
            return 0;
    }
}

version (Posix)
@("AnonFile: closed in a program started from this one")
unittest
{
    import core.sys.posix.fcntl : F_GETFD, FD_CLOEXEC, fcntl;
    import std.file : rmdirRecurse;

    const folder = testFolder("cloexec");
    scope (exit)
        rmdirRecurse(folder);
    AnonFile file;
    file.create(folder);
    assert((fcntl(file.handle, F_GETFD) & FD_CLOEXEC) != 0);
}
