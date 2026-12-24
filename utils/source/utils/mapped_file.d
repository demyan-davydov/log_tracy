//! Read-only memory mapped file that survives the loss of its storage and grows in place
//! as the file is written (MappedFile.grow: room reserved after it; on Windows what is
//! written later is read into private memory there).
//!
//! When the medium of a mapped file goes away (a USB disk is pulled, an I/O
//! error, the file is truncated), touching a page that is not in memory yet
//! raises a hardware fault instead of an error code: SIGBUS on POSIX,
//! EXCEPTION_IN_PAGE_ERROR on Windows. Unhandled, it kills the process.
//!
//! Every MappedFile registers its address range in a process-wide table. The
//! fault handler checks whether the faulting address belongs to one of them:
//!   * if it does, the file is marked lost and the failed page is replaced by
//!     a page of zeros, so the interrupted read completes (reading zeros) and
//!     the code can check lost() and stop using the file;
//!   * otherwise the fault is passed on, so real bugs still crash as before.
module utils.mapped_file;

import core.atomic : atomicLoad, atomicStore, cas, MemoryOrder;

version (Posix)
    alias FileHandle = int; //! An open file: a descriptor
else version (Windows)
{
    import core.sys.windows.windows : HANDLE;

    alias FileHandle = HANDLE; //! An open file: a handle
}

//! What MappedFile.grow found
enum Growth
{
    none, // the same size, or the file can't grow (no room reserved, lost)
    grew, // data() is longer: the bytes of before at the same place
    shrank, // the file is shorter than its data: what was cut reads as zeros when touched
}

//! @brief Read-only mapping of a whole file. Not copyable: it owns the mapping.
//! It may grow in place (grow()): room is reserved after the file, so data() gets longer
//! with the bytes of before at the same address. Read data() on any thread; grow() on one.
struct MappedFile
{
    private const(ubyte)* _ptr;
    private shared size_t _length; // of data(): published after its bytes are mapped
    private size_t _reserved; // the address space from _ptr the file may grow into; 0: it doesn't grow
    private size_t _slot = noSlot;

    version (Posix)
    {
        private int _fd = -1; // kept open while the file may grow
        // The bytes from _ptr mapped from the file, whole pages: past data() when a step is
        // mapped ahead of the file (grow), never read there
        private size_t _mapped;
    }

    version (Windows)
    {
        import core.sys.windows.windows : HANDLE;

        private HANDLE _file;
        private HANDLE _mapping;
        // Of a file that grows: the bytes from _ptr mapped as a view of the file, whole 64K
        // pieces of it; the rest of data() is private memory the file is read into (a view
        // can't take the place of memory being read by other threads)
        private size_t _viewLength;
        private bool _readFailed; // a read of what was written failed: the file is lost
        private size_t _dropped; // the private memory before it is given back (dropHead)
    }

    @disable this(this);

    //! @brief Maps the file of an open descriptor (Posix) or handle (Windows), which may grow as
    //! the one that made it writes to it. It keeps a copy of it: the caller's stays the caller's
    //! (and the file lives while either is open)
    //! @param room - the address space to reserve for it to grow into (a stream that runs for
    //! days: addresses only, nothing is committed); 0, or more than can be had: the usual (roomFor)
    //! @throws Exception if it can't be copied or mapped
    static MappedFile of(FileHandle handle, size_t room = 0)
    {
        MappedFile file;
        version (Posix)
        {
            import core.sys.posix.fcntl : fcntl;
            import std.exception : errnoEnforce;

            // Not in druntime for either (sys/fcntl.h of macOS, fcntl-linux.h of glibc)
            version (OSX)
                enum F_DUPFD_CLOEXEC = 67;
            else version (linux)
                enum F_DUPFD_CLOEXEC = 1030;
            else
                import core.sys.posix.fcntl : F_DUPFD_CLOEXEC;

            // The copy closed on exec from the start, as the file itself (AnonFile)
            const copy = fcntl(handle, F_DUPFD_CLOEXEC, 0);
            errnoEnforce(copy != -1, "Can't copy the descriptor of the file");
            file.mapDescriptor(copy, "the file", room);
        }
        else version (Windows)
        {
            import core.sys.windows.windows;
            import std.exception : enforce;
            import std.windows.syserror : sysErrorString;

            HANDLE copy;
            auto process = GetCurrentProcess();
            enforce(DuplicateHandle(process, handle, process, &copy, 0, false, DUPLICATE_SAME_ACCESS),
                "Can't copy the handle of the file: " ~ sysErrorString(GetLastError()));
            file._file = copy;
            file.mapOpened("the file", room);
        }
        if (file._length > 0 || file._reserved > 0)
            file._slot = registerRange(file._ptr, file.guardedLength);
        return file;
    }

    //! @brief Maps the whole file `path` as it is now: it doesn't grow (no room reserved for it, and on
    //! Posix no descriptor kept open: the mapping is enough). What many files mapped at once are
    //! mapped with: the volumes of an archive
    //! @throws Exception if the file can't be opened or mapped
    static MappedFile fixed(string path)
    {
        MappedFile file;
        file.mapFile(path, false);
        if (file._length > 0 || file._reserved > 0)
            file._slot = registerRange(file._ptr, file.guardedLength);
        return file;
    }

    //! @brief Maps the whole file `path` for reading.
    //! @throws Exception if the file can't be opened or mapped, or is no regular file (Posix: a pipe, a
    //! device, a folder)
    this(string path)
    {
        mapFile(path);
        if (_length > 0 || _reserved > 0)
            _slot = registerRange(_ptr, guardedLength);
    }

    ~this()
    {
        close();
    }

    //! @brief Unmaps the file. Idempotent; the destructor calls it as well.
    void close() nothrow @nogc
    {
        const bool wasLost = _slot != noSlot && isLostSlot(_slot);
        if (_slot != noSlot)
        {
            unregisterRange(_slot);
            _slot = noSlot;
        }
        unmapFile(wasLost);
        _ptr = null;
        atomicStore(_length, 0);
        _reserved = 0;
    }

    //! @return the content of the file; reads as zeros after the file is lost
    const(ubyte)[] data() const pure nothrow @nogc @property
    {
        return _ptr[0 .. atomicLoad!(MemoryOrder.acq)(_length)];
    }

    //! @brief Reads the bytes of the file at `offset` into `into`, by a read of the file, not through the
    //! mapping: a reader that goes through the file in big blocks (the split into records) takes its
    //! bytes at the speed of the disk, where the mapping faults in page by page
    //! @return the bytes put into `into`: as many as it holds, fewer where data() ends. A file whose
    //! storage is gone reads zeros there and is lost, as a read of data() does. Without a descriptor
    //! (`fixed`) and for the part of a file that grew in memory it copies from the mapping, page faults
    //! and all. Any thread
    size_t readAt(size_t offset, scope ubyte[] into) nothrow @nogc
    {
        import core.stdc.string : memcpy;

        const length = atomicLoad!(MemoryOrder.acq)(_length);
        if (offset >= length || into.length == 0)
            return 0;
        const count = into.length < length - offset ? into.length : length - offset;
        size_t done = 0;
        version (Posix)
        {
            if (_fd != -1)
            {
                done = readFile(offset, into[0 .. count]);
                if (done < count) // the file is shorter than its mapping, or its medium is gone
                    into[done .. count] = 0, loseSlot(_slot);
                return count;
            }
        }
        else version (Windows)
        {
            // The bytes of the file's own view are read from the file; what a file that grows was read
            // into is private memory, copied
            const viewEnd = _reserved ? _viewLength : length;
            if (offset < viewEnd)
            {
                const inView = count < viewEnd - offset ? count : viewEnd - offset;
                done = readFile(offset, into[0 .. inView]);
                if (done < inView)
                {
                    into[done .. count] = 0;
                    _readFailed = true;
                    return count;
                }
            }
        }
        // Through the mapping: no descriptor kept, or the bytes in private memory. A fault is the guard's
        memcpy(into.ptr + done, _ptr + offset + done, count - done);
        return count;
    }

    //! @brief Reads the bytes the file has at `offset` now into `into`, by a read of the file; a failure
    //! doesn't lose the file. Any thread
    //! @return the bytes read, fewer than asked if the file ends before, its medium is gone or it can't
    //! grow (no descriptor is kept, Posix)
    size_t readFile(size_t offset, scope ubyte[] into) const nothrow @nogc
    {
        size_t done = 0;
        version (Posix)
        {
            import core.stdc.errno : EINTR, errno;
            import core.sys.posix.unistd : pread;

            while (_fd != -1 && done < into.length)
            {
                // Not more than a call takes (macOS fails past INT_MAX, which would read as a lost medium)
                const left = into.length - done;
                const want = left < maxReadCall ? left : maxReadCall;
                const got = pread(_fd, into.ptr + done, want, cast(long)(offset + done));
                if (got < 0 && errno == EINTR)
                    continue;
                if (got <= 0)
                    break;
                done += got;
            }
        }
        else version (Windows)
        {
            import core.sys.windows.windows : DWORD, OVERLAPPED, ReadFile;

            while (done < into.length)
            {
                OVERLAPPED at;
                at.Offset = cast(DWORD)(offset + done);
                at.OffsetHigh = cast(DWORD)(cast(ulong)(offset + done) >> 32);
                const left = into.length - done;
                const want = cast(DWORD)(left < maxReadCall ? left : maxReadCall);
                DWORD got;
                if (!ReadFile(cast(HANDLE) _file, into.ptr + done, want, &got, &at) || got == 0)
                    break;
                done += got;
            }
        }
        return done;
    }

    //! When the file was written last, in units of the system: to compare with another answer. 0: not
    //! known (a file that can't grow, its medium is gone)
    long lastWritten() const nothrow @nogc @property
    {
        version (Posix)
        {
            import core.sys.posix.sys.stat : fstat, stat_t;

            stat_t st;
            if (_fd == -1 || fstat(_fd, &st) != 0)
                return 0;
            version (OSX)
                return st.st_mtimespec.tv_sec * 1_000_000_000L + st.st_mtimespec.tv_nsec;
            // druntime gives some architectures no timespec here, but the two halves of it
            else static if (__traits(hasMember, stat_t, "st_mtim"))
                return st.st_mtim.tv_sec * 1_000_000_000L + st.st_mtim.tv_nsec;
            else
                return st.st_mtime * 1_000_000_000L + st.st_mtimensec;
        }
        else version (Windows)
        {
            import core.sys.windows.windows : FILETIME, GetFileTime;

            FILETIME time;
            if (!GetFileTime(cast(HANDLE) _file, null, null, &time))
                return 0;
            return cast(long)(cast(ulong) time.dwHighDateTime << 32 | time.dwLowDateTime);
        }
        else
            return 0;
    }

    //! @brief Takes the bytes written to the file since it was mapped or last grown:
    //! data() gets longer, the bytes of before at the same place. One thread at a time.
    Growth grow() nothrow @nogc
    {
        version (Posix)
        {
            import core.sys.posix.sys.mman : mmap, MAP_FAILED, MAP_FIXED, MAP_SHARED, PROT_READ;
            import core.sys.posix.sys.stat : fstat, stat_t;

            if (_fd == -1 || lost)
                return Growth.none;
            stat_t st;
            if (fstat(_fd, &st) != 0)
                return Growth.none;
            const old = atomicLoad(_length); // this thread is its only writer
            size_t size = cast(size_t) st.st_size;
            if (size < old)
                return Growth.shrank;
            if (size > _reserved)
                size = _reserved; // grown past its room: it stops growing
            if (size == old)
                return Growth.none;
            // The pages mapped stay: a shared page of the file shows what is written into it,
            // the last one partly past the old end and the pages of a step mapped ahead of the
            // file alike. Past them a step more is mapped at once (growStep), past the end of
            // the file: such a page faults when touched, and data() never reaches one. A file
            // system that refuses to map past the end gets what the file has, as before
            if (size > _mapped)
            {
                size_t to = pageCeil(size > _mapped + growStep ? size : _mapped + growStep);
                if (to > _reserved)
                    to = _reserved;
                if (mmap(cast(void*)(_ptr + _mapped), to - _mapped, PROT_READ, MAP_SHARED | MAP_FIXED,
                        _fd, _mapped) == MAP_FAILED)
                {
                    to = pageCeil(size);
                    if (to > _reserved)
                        to = _reserved;
                    if (mmap(cast(void*)(_ptr + _mapped), to - _mapped, PROT_READ, MAP_SHARED | MAP_FIXED,
                            _fd, _mapped) == MAP_FAILED)
                        return Growth.none;
                }
                _mapped = to;
            }
            extendRange(_slot, cast(size_t) _ptr + size); // before a reader may touch the bytes
            atomicStore!(MemoryOrder.rel)(_length, size);
            return Growth.grew;
        }
        else version (Windows)
        {
            import core.sys.windows.windows : GetFileSizeEx, LARGE_INTEGER;

            if (!_reserved || lost)
                return Growth.none;
            LARGE_INTEGER fileSize;
            if (!GetFileSizeEx(_file, &fileSize))
                return Growth.none;
            const old = atomicLoad(_length); // this thread is its only writer
            size_t size = cast(size_t) fileSize.QuadPart;
            if (size < old)
                return Growth.shrank;
            if (size > _reserved)
                size = _reserved; // grown past its room: it stops growing
            if (size - old > readPerGrow)
                size = old + readPerGrow; // the rest by the next ones: the window doesn't wait the disk
            if (size == old)
                return Growth.none;
            if (!readTo(size))
                _readFailed = true;
            return atomicLoad(_length) > old ? Growth.grew : Growth.none;
        }
        else
            return Growth.none;
    }

    //! @brief Lets the memory of the bytes before `upTo` go: nobody reads them any more. On
    //! Windows what a file that grows was read into is private memory, given back here in
    //! whole pages (a read of them faults from now on: no reader may touch them); the view of
    //! its first bytes stays. On Posix nothing: the pages of the file are the system's cache,
    //! and a hole made in the file (AnonFile.release) takes them away. One thread, as grow()
    void dropHead(size_t upTo) nothrow @nogc
    {
        version (Windows)
        {
            import core.sys.windows.windows : MEM_DECOMMIT, VirtualFree;

            if (!_reserved)
                return;
            const length = atomicLoad(_length);
            if (upTo > length)
                upTo = length;
            const page = pageSize();
            const from = _dropped > _viewLength ? _dropped : pageCeil(_viewLength);
            const to = upTo & ~(page - 1);
            if (to <= from)
                return;
            if (VirtualFree(cast(void*)(_ptr + from), to - from, MEM_DECOMMIT))
                _dropped = to;
        }
    }

    //! The address space the file may grow into: what grow() can't pass. 0 when it doesn't grow
    size_t room() const nothrow @nogc @property
    {
        return _reserved;
    }

    //! @return true once a read of the file failed: its storage is gone
    bool lost() const nothrow @nogc @property
    {
        version (Windows)
            if (_readFailed)
                return true;
        return _slot != noSlot && isLostSlot(_slot);
    }

    //! The bytes from _ptr a read of which may fault (the fault handler guards them): the
    //! mapping of the file, not the private memory a file that grows is read into on Windows
    private size_t guardedLength() const nothrow @nogc
    {
        version (Windows)
            if (_reserved)
                return _viewLength;
        return atomicLoad(_length);
    }

    version (Posix)
    {
        //! @param grows - room is reserved for it to grow into (fixed(): none)
        private void mapFile(string path, bool grows = true)
        {
            import core.sys.posix.fcntl : open, O_NONBLOCK, O_RDONLY;
            import core.sys.posix.sys.stat : fstat, S_ISREG, stat_t;
            import core.sys.posix.unistd : posixClose = close;
            import std.exception : errnoEnforce;
            import std.string : toStringz;
            import utils.tr_text : TrTextException, trText;

            // Not waited for: a pipe with no writer, a port with no carrier would hold the caller. For a
            // file it means nothing
            const fd = open(path.toStringz, O_RDONLY | O_NONBLOCK);
            errnoEnforce(fd != -1, "Can't open " ~ path);
            stat_t st;
            if (fstat(fd, &st) == 0 && !S_ISREG(st.st_mode))
            {
                posixClose(fd);
                throw new TrTextException(trText("{path} is not a file", "path", path));
            }
            mapDescriptor(fd, path, 0, grows);
        }

        //! Maps the file of `fd`, which it owns from now on: closed unless the file may grow
        //! (`what` names it in an error; `room`: see of(); `grows`: see mapFile)
        private void mapDescriptor(int fd, string what, size_t room = 0, bool grows = true)
        {
            import core.sys.posix.sys.mman : mmap, munmap, MAP_ANON, MAP_FAILED, MAP_FIXED, MAP_PRIVATE,
                MAP_SHARED, PROT_NONE, PROT_READ;
            import core.sys.posix.sys.stat : fstat, stat_t;
            import core.sys.posix.unistd : posixClose = close;
            import std.exception : errnoEnforce;

            alias path = what;
            bool keep = false; // the file may grow: the descriptor stays open
            scope (exit)
                if (!keep)
                    posixClose(fd); // the mapping keeps its own reference

            stat_t st;
            errnoEnforce(fstat(fd, &st) == 0, "Can't stat " ~ path);
            const size = cast(size_t) st.st_size;

            // Room to grow into: addresses only, nothing is committed. The room asked for, else
            // the usual one (an address space limit may take one and not the other)
            size_t reserve = grows ? roomAsked(room, size) : 0;
            void* base = reserve ? mmap(null, reserve, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0) : MAP_FAILED;
            if (grows && base == MAP_FAILED && reserve != roomFor(size))
            {
                reserve = roomFor(size);
                base = reserve ? mmap(null, reserve, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0) : MAP_FAILED;
            }
            if (base != MAP_FAILED)
            {
                if (size > 0 && mmap(base, size, PROT_READ, MAP_SHARED | MAP_FIXED, fd, 0) == MAP_FAILED)
                {
                    munmap(base, reserve);
                    errnoEnforce(false, "Can't map " ~ path);
                }
                _ptr = cast(const(ubyte)*) base;
                atomicStore(_length, size);
                _reserved = reserve;
                _mapped = pageCeil(size);
                _fd = fd;
                keep = true;
                return;
            }

            // No room (not asked, or an address space limit): mapped as it is, it doesn't grow
            if (size == 0)
                return; // nothing to map
            void* ptr = mmap(null, size, PROT_READ, MAP_SHARED, fd, 0);
            errnoEnforce(ptr != MAP_FAILED, "Can't map " ~ path);
            _ptr = cast(const(ubyte)*) ptr;
            atomicStore(_length, size);
        }

        private void unmapFile(bool wasLost) nothrow @nogc
        {
            import core.sys.posix.sys.mman : munmap;
            import core.sys.posix.unistd : posixClose = close;

            // Pages replaced after a loss are part of the same range
            const length = _reserved ? _reserved : atomicLoad(_length);
            if (length > 0)
                munmap(cast(void*) _ptr, length);
            if (_fd != -1)
                posixClose(_fd);
            _fd = -1;
            _mapped = 0;
        }
    }
    else version (Windows)
    {
        //! @param grows - room is reserved for it to grow into (fixed(): none)
        private void mapFile(string path, bool grows = true)
        {
            import core.sys.windows.windows;
            import std.exception : enforce;
            import std.utf : toUTF16z;
            import std.windows.syserror : sysErrorString;

            _file = CreateFileW(path.toUTF16z, GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null,
                OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            enforce(_file != INVALID_HANDLE_VALUE, "Can't open " ~ path ~ ": " ~ sysErrorString(GetLastError()));
            mapOpened(path, 0, grows);
        }

        //! Maps the file of `_file` (open, which it owns from now on); `path` names it in an error,
        //! `room`: see of(), `grows`: see mapFile
        private void mapOpened(string path, size_t room = 0, bool grows = true)
        {
            import core.sys.windows.windows;
            import std.exception : enforce;
            import std.windows.syserror : sysErrorString;

            string error(string what)
            {
                return what ~ " " ~ path ~ ": " ~ sysErrorString(GetLastError());
            }

            LARGE_INTEGER size;
            enforce(GetFileSizeEx(_file, &size), error("Can't get the size of"));
            if (grows && (mapToGrow(cast(size_t) size.QuadPart, roomAsked(room, cast(size_t) size.QuadPart))
                || mapToGrow(cast(size_t) size.QuadPart, roomFor(cast(size_t) size.QuadPart))))
            {
                enforce(!_readFailed, error("Can't read"));
                return;
            }
            if (size.QuadPart == 0)
                return; // nothing to map (and CreateFileMapping rejects it)

            _mapping = CreateFileMappingW(_file, null, PAGE_READONLY, 0, 0, null);
            enforce(_mapping !is null, error("Can't map"));

            void* ptr = MapViewOfFile(_mapping, FILE_MAP_READ, 0, 0, 0);
            enforce(ptr !is null, error("Can't map a view of"));
            _ptr = cast(const(ubyte)*) ptr;
            atomicStore(_length, cast(size_t) size.QuadPart);
        }

        //! @brief Maps the file of `size` bytes so that it may grow, in placeholders of the
        //! address space (Windows 10 1803+): whole 64K pieces of it as a view, the rest
        //! read into private memory after it, `reserve` bytes of room reserved from its start
        //! @return false if it can't be (an older Windows, no room): nothing is mapped then
        private bool mapToGrow(size_t size, size_t reserve)
        {
            import core.sys.windows.windows;

            const api = placeholders();
            if (api.virtualAlloc2 is null || api.mapViewOfFile3 is null || reserve == 0)
                return false;
            auto process = GetCurrentProcess();
            void* base = api.virtualAlloc2(process, null, reserve, MEM_RESERVE | memReservePlaceholder,
                PAGE_NOACCESS, null, 0);
            if (base is null)
                return false;
            const view = size & ~(allocationGranularity() - 1);
            auto rest = cast(void*)(cast(ubyte*) base + view);
            if (view > 0)
            {
                // The placeholder split in two: the view takes the first one
                if (!VirtualFree(base, view, MEM_RELEASE | memPreservePlaceholder))
                {
                    VirtualFree(base, 0, MEM_RELEASE);
                    return false;
                }
                _mapping = CreateFileMappingW(_file, null, PAGE_READONLY, 0, 0, null);
                if (_mapping is null || api.mapViewOfFile3(_mapping, process, base, 0, view,
                        memReplacePlaceholder, PAGE_READONLY, null, 0) is null)
                {
                    if (_mapping !is null)
                        CloseHandle(_mapping);
                    _mapping = null;
                    VirtualFree(base, 0, MEM_RELEASE);
                    VirtualFree(rest, 0, MEM_RELEASE);
                    return false;
                }
            }
            if (api.virtualAlloc2(process, rest, reserve - view, MEM_RESERVE | memReplacePlaceholder,
                    PAGE_READWRITE, null, 0) is null)
            {
                if (view > 0)
                    UnmapViewOfFile(base);
                VirtualFree(rest, 0, MEM_RELEASE);
                if (_mapping !is null)
                    CloseHandle(_mapping);
                _mapping = null;
                return false;
            }
            _ptr = cast(const(ubyte)*) base;
            _reserved = reserve;
            _viewLength = view;
            atomicStore(_length, view);
            if (!readTo(size))
                _readFailed = true;
            return true;
        }

        //! @brief Reads the file from the end of data() to `size` into the private memory
        //! after the view, committed as it goes; data() gets the bytes read
        //! @return false if a read failed (what was read before is kept)
        private bool readTo(size_t size) nothrow @nogc
        {
            import core.sys.windows.windows;

            size_t length = atomicLoad(_length);
            if (size <= length)
                return true;
            auto at = cast(void*)(_ptr + length);
            if (VirtualAlloc(at, size - length, MEM_COMMIT, PAGE_READWRITE) is null)
                return false;
            bool ok = true;
            while (length < size)
            {
                OVERLAPPED offset;
                offset.Offset = cast(DWORD) length;
                offset.OffsetHigh = cast(DWORD)(cast(ulong) length >> 32);
                const left = size - length;
                const want = cast(DWORD)(left < (1u << 30) ? left : (1u << 30));
                DWORD read;
                if (!ReadFile(_file, cast(void*)(_ptr + length), want, &read, &offset))
                {
                    ok = false;
                    break;
                }
                if (read == 0)
                    break; // shorter meanwhile: the next grow() tells it
                length += read;
            }
            atomicStore!(MemoryOrder.rel)(_length, length);
            return ok;
        }

        private void unmapFile(bool wasLost) nothrow @nogc
        {
            import core.sys.windows.windows;

            if (_reserved)
            {
                if (_viewLength > 0)
                {
                    if (wasLost) // the view was replaced by reserved memory
                        VirtualFree(cast(void*) _ptr, 0, MEM_RELEASE);
                    else
                        UnmapViewOfFile(cast(void*) _ptr);
                }
                VirtualFree(cast(void*)(_ptr + _viewLength), 0, MEM_RELEASE);
                _viewLength = 0;
                _readFailed = false;
                _dropped = 0;
            }
            else if (atomicLoad(_length) > 0)
            {
                if (wasLost) // the view was replaced by reserved memory
                    VirtualFree(cast(void*) _ptr, 0, MEM_RELEASE);
                else
                    UnmapViewOfFile(cast(void*) _ptr);
            }
            if (_mapping !is null)
                CloseHandle(_mapping);
            if (_file !is null && _file != INVALID_HANDLE_VALUE)
                CloseHandle(_file);
            _mapping = null;
            _file = null;
        }
    }
    else
        static assert(0, "MappedFile: unsupported platform");
}

//! The least room a file has to grow into, past its size
private enum ulong leastRoom = 64UL << 30;

//! The address space reserved for a file of `size` bytes to grow into: a few times its size,
//! and `leastRoom` more at least, in whole 64K pieces (a placeholder of Windows of another size
//! isn't made, and the file then doesn't grow); 0 where addresses are too few (a 32-bit build)
private size_t roomFor(size_t size) pure nothrow @nogc @safe
{
    static if (size_t.sizeof < 8)
        return 0;
    else
    {
        enum size_t piece = 64 << 10; // the allocation granularity of Windows, whole pages anywhere
        const times = size <= size_t.max / 4 ? size * 4 : size_t.max - piece;
        const room = times > size + leastRoom ? times : size + leastRoom;
        return (room + piece - 1) & ~(piece - 1);
    }
}

//! The room asked for a file of `size` bytes (MappedFile.of): whole 64K pieces, not less than
//! the file; 0 asked, or more than the addresses there are: the usual one (roomFor)
private size_t roomAsked(size_t room, size_t size) pure nothrow @nogc @safe
{
    enum size_t piece = 64 << 10;
    if (room == 0 || room > size_t.max / 2)
        return roomFor(size);
    const least = room > size ? room : size;
    return (least + piece - 1) & ~(piece - 1);
}

//! What grow() maps ahead of a file at once (Posix): a mapping is a region of its own on
//! macOS, which doesn't join them, so a piece at every grow of a file written for days makes
//! millions (a trial value: a few a gigabyte)
private enum size_t growStep = 64 << 20;

private size_t pageSize() nothrow @nogc
{
    version (Posix)
    {
        import core.sys.posix.unistd : sysconf, _SC_PAGESIZE;

        return cast(size_t) sysconf(_SC_PAGESIZE);
    }
    else
    {
        import core.sys.windows.windows : GetSystemInfo, SYSTEM_INFO;

        SYSTEM_INFO info;
        GetSystemInfo(&info);
        return info.dwPageSize;
    }
}

version (Windows)
{
    import core.sys.windows.windows : HANDLE;

    //! The most a grow() reads at once into the private memory of a file that grows
    private enum size_t readPerGrow = 16 << 20;

    // Placeholders of the address space (Windows 10 1803+), not in the headers of druntime
    private enum uint memReservePlaceholder = 0x0004_0000;
    private enum uint memReplacePlaceholder = 0x0000_4000;
    private enum uint memPreservePlaceholder = 0x0000_0002;

    private alias VirtualAlloc2Fn = extern (Windows) void* function(HANDLE process, void* base, size_t size,
        uint type, uint protection, void* parameters, uint count) nothrow @nogc;
    private alias MapViewOfFile3Fn = extern (Windows) void* function(HANDLE mapping, HANDLE process, void* base,
        ulong offset, size_t size, uint type, uint protection, void* parameters, uint count) nothrow @nogc;

    private struct PlaceholderApi
    {
        VirtualAlloc2Fn virtualAlloc2;
        MapViewOfFile3Fn mapViewOfFile3;
    }

    //! The functions of placeholders, null where the system has none
    private PlaceholderApi placeholders() nothrow @nogc
    {
        import core.sys.windows.windows : GetModuleHandleW, GetProcAddress;

        __gshared PlaceholderApi api;
        __gshared bool looked;
        if (!looked)
        {
            if (auto module_ = GetModuleHandleW("kernelbase.dll"w.ptr))
            {
                api.virtualAlloc2 = cast(VirtualAlloc2Fn) GetProcAddress(module_, "VirtualAlloc2");
                api.mapViewOfFile3 = cast(MapViewOfFile3Fn) GetProcAddress(module_, "MapViewOfFile3");
            }
            looked = true;
        }
        return api;
    }

    private size_t allocationGranularity() nothrow @nogc
    {
        import core.sys.windows.windows : GetSystemInfo, SYSTEM_INFO;

        SYSTEM_INFO info;
        GetSystemInfo(&info);
        return info.dwAllocationGranularity;
    }
}

//! `length` rounded up to whole pages
private size_t pageCeil(size_t length) nothrow @nogc
{
    const page = pageSize();
    return (length + page - 1) & ~(page - 1);
}

// ─── Registry of guarded ranges ────────────────────────────────────────────
// Read by the fault handler, which may run on any thread at any time: no
// locks and no allocations there, only atomics on a fixed table.

private enum size_t noSlot = size_t.max;
// Open logs, and the volumes of the archives being read, at a time (utils.archive.mapped_volumes)
private enum size_t maxSlots = 1024;

private enum SlotState : int
{
    free,
    reserving, // being registered or unregistered
    active,
    remapping, // Windows: the view is being replaced after a loss
    lost,
}

private struct Slot
{
    shared size_t begin;
    shared size_t end;
    shared int state; // SlotState
}

private __gshared Slot[maxSlots] g_slots;
private __gshared size_t g_pageSize;

//! @throws TrTextException if every slot is taken
private size_t registerRange(const(void)* begin, size_t length)
{
    installFaultHandler();

    foreach (i, ref slot; g_slots)
    {
        if (!cas(&slot.state, cast(int) SlotState.free, cast(int) SlotState.reserving))
            continue;
        atomicStore(slot.begin, cast(size_t) begin);
        atomicStore(slot.end, cast(size_t) begin + length);
        atomicStore!(MemoryOrder.rel)(slot.state, cast(int) SlotState.active);
        return i;
    }
    // Rare (it takes hundreds of logs, or of volumes of archives), but the user can do something
    import utils.tr_text : TrTextException, trText;

    throw new TrTextException(trText("too many files are open at once: close some of the logs"));
}

//! The range of slot `i` ends at `end` now: a file grown in place
private void extendRange(size_t i, size_t end) nothrow @nogc
{
    if (i != noSlot)
        atomicStore!(MemoryOrder.rel)(g_slots[i].end, end);
}

private void unregisterRange(size_t i) nothrow @nogc
{
    atomicStore!(MemoryOrder.rel)(g_slots[i].state, cast(int) SlotState.reserving);
    atomicStore(g_slots[i].begin, 0);
    atomicStore(g_slots[i].end, 0);
    atomicStore!(MemoryOrder.rel)(g_slots[i].state, cast(int) SlotState.free);
}

//! The bytes one read of a file asks for at most (readAt)
private enum size_t maxReadCall = 1 << 30;

//! The file of slot `i` is lost: a read of it failed (not a fault, which the handler marks itself)
private void loseSlot(size_t i) nothrow @nogc
{
    if (i != noSlot)
        cas(&g_slots[i].state, cast(int) SlotState.active, cast(int) SlotState.lost);
}

private bool isLostSlot(size_t i) nothrow @nogc
{
    const state = atomicLoad!(MemoryOrder.acq)(g_slots[i].state);
    return state == SlotState.lost || state == SlotState.remapping;
}

//! @return the slot whose range contains `address`, or noSlot
private size_t findSlot(size_t address) nothrow @nogc
{
    foreach (i, ref slot; g_slots)
    {
        const state = atomicLoad!(MemoryOrder.acq)(slot.state);
        if (state == SlotState.free || state == SlotState.reserving)
            continue;
        if (address >= atomicLoad(slot.begin) && address < atomicLoad(slot.end))
            return i;
    }
    return noSlot;
}

private size_t pageOf(size_t address) nothrow @nogc
{
    return address & ~(g_pageSize - 1);
}

// ─── Fault handlers ────────────────────────────────────────────────────────

private __gshared bool g_handlerInstalled;

version (Posix)
{
    import core.sys.posix.signal : sigaction, sigaction_t, siginfo_t, sigemptyset,
        SA_SIGINFO, SIGBUS, SIG_DFL, SIG_IGN;

    private __gshared sigaction_t g_previousAction;

    private void installFaultHandler()
    {
        import core.sys.posix.unistd : sysconf, _SC_PAGESIZE;

        synchronized
        {
            if (g_handlerInstalled)
                return;
            g_pageSize = cast(size_t) sysconf(_SC_PAGESIZE);

            sigaction_t action;
            action.sa_sigaction = cast(typeof(action.sa_sigaction))&onSigBus;
            action.sa_flags = SA_SIGINFO;
            sigemptyset(&action.sa_mask);
            if (sigaction(SIGBUS, &action, &g_previousAction) != 0)
                throw new Exception("Can't install the SIGBUS handler");
            g_handlerInstalled = true;
        }
    }

    private extern (C) void onSigBus(int signal, siginfo_t* info, void* context) nothrow @nogc
    {
        import core.sys.posix.sys.mman : mmap, MAP_ANON, MAP_FAILED, MAP_FIXED, MAP_PRIVATE, PROT_READ;

        const address = cast(size_t) info.si_addr;
        const i = findSlot(address);
        if (i != noSlot)
        {
            // Replace the unreadable page with zeros: the faulting read is
            // restarted on return and succeeds
            void* page = cast(void*) pageOf(address);
            if (mmap(page, g_pageSize, PROT_READ, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0) != MAP_FAILED)
            {
                atomicStore!(MemoryOrder.rel)(g_slots[i].state, cast(int) SlotState.lost);
                return;
            }
        }

        // Not ours (or the page could not be replaced): behave as without us
        if ((g_previousAction.sa_flags & SA_SIGINFO) && g_previousAction.sa_sigaction !is null)
        {
            (cast(void function(int, siginfo_t*, void*) nothrow @nogc) g_previousAction.sa_sigaction)(
                signal, info, context);
            return;
        }
        if (g_previousAction.sa_handler == SIG_DFL || g_previousAction.sa_handler == SIG_IGN)
        {
            // Restore the default action; returning re-raises the fault with it
            sigaction_t defaultAction;
            defaultAction.sa_handler = SIG_DFL;
            sigemptyset(&defaultAction.sa_mask);
            sigaction(SIGBUS, &defaultAction, null);
            return;
        }
        (cast(void function(int) nothrow @nogc) g_previousAction.sa_handler)(signal);
    }
}
else version (Windows)
{
    import core.sys.windows.windows;

    private void installFaultHandler()
    {
        synchronized
        {
            if (g_handlerInstalled)
                return;
            SYSTEM_INFO info;
            GetSystemInfo(&info);
            g_pageSize = info.dwPageSize;

            if (AddVectoredExceptionHandler(1, &onException) is null)
                throw new Exception("Can't install the exception handler");
            g_handlerInstalled = true;
        }
    }

    // A view of a mapped file can't have single pages replaced. After the
    // first failed read the whole view is unmapped and its address range
    // reserved instead; pages are committed (as zeros) one at a time when an
    // access violation hits them.
    private extern (Windows) LONG onException(EXCEPTION_POINTERS* pointers) nothrow @nogc
    {
        auto record = pointers.ExceptionRecord;
        const code = record.ExceptionCode;
        if ((code != EXCEPTION_IN_PAGE_ERROR && code != EXCEPTION_ACCESS_VIOLATION)
            || record.NumberParameters < 2)
            return EXCEPTION_CONTINUE_SEARCH;

        const address = cast(size_t) record.ExceptionInformation[1];
        const i = findSlot(address);
        if (i == noSlot)
            return EXCEPTION_CONTINUE_SEARCH;

        auto slot = &g_slots[i];
        void* begin = cast(void*) atomicLoad(slot.begin);

        if (code == EXCEPTION_IN_PAGE_ERROR
            && cas(&slot.state, cast(int) SlotState.active, cast(int) SlotState.remapping))
        {
            const length = atomicLoad(slot.end) - cast(size_t) begin;
            UnmapViewOfFile(begin);
            const reserved = VirtualAlloc(begin, length, MEM_RESERVE, PAGE_READONLY);
            atomicStore!(MemoryOrder.rel)(slot.state, cast(int) SlotState.lost);
            if (reserved is null)
                return EXCEPTION_CONTINUE_SEARCH; // the range was taken meanwhile
        }

        // Another thread may be replacing the view right now
        while (atomicLoad!(MemoryOrder.acq)(slot.state) == SlotState.remapping)
            SwitchToThread();
        if (atomicLoad!(MemoryOrder.acq)(slot.state) != SlotState.lost)
            return EXCEPTION_CONTINUE_SEARCH; // a real access violation

        if (VirtualAlloc(cast(void*) pageOf(address), g_pageSize, MEM_COMMIT, PAGE_READONLY) is null)
            return EXCEPTION_CONTINUE_SEARCH;
        return EXCEPTION_CONTINUE_EXECUTION;
    }
}

// =============================================================================
// Unit tests
// =============================================================================

version (unittest)
{
    private void append(string path, const(void)[] bytes)
    {
        import std.stdio : File;

        auto file = File(path, "ab");
        file.rawWrite(bytes);
    }

    //! Writes `bytes` over the file: std.file.write opens it shared with no one, which
    //! Windows refuses while the file is open here
    private void rewrite(string path, const(void)[] bytes)
    {
        import std.stdio : File;

        auto file = File(path, "wb");
        file.rawWrite(bytes);
    }
}

@("roomFor: whole 64K pieces, as the placeholders of Windows take them")
unittest
{
    static if (size_t.sizeof == 8)
        foreach (size; [0, 5, 65_535, 65_536, 1_000_003])
        {
            const room = roomFor(size);
            assert(room % 65_536 == 0 && room >= size + leastRoom);
        }
}

@("MappedFile.fixed: the whole file as it is, no room to grow into: grow takes nothing more")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "mapped_file_fixed.bin");
    write(path, "hello");
    scope (exit)
        remove(path);
    auto file = MappedFile.fixed(path);
    scope (exit)
        file.close();
    assert(cast(const(char)[]) file.data == "hello");
    assert(file.room == 0, "no room reserved");
    append(path, " world");
    assert(file.grow() == Growth.none && cast(const(char)[]) file.data == "hello");
}

version (Posix)
@("MappedFile.fixed: no descriptor kept open, the mapping is enough")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "mapped_file_fixed_fd.bin");
    write(path, "hello");
    scope (exit)
        remove(path);
    auto file = MappedFile.fixed(path);
    scope (exit)
        file.close();
    assert(file._fd == -1);
    assert(cast(const(char)[]) file.data == "hello");
}

@("MappedFile.fixed: hundreds of files mapped at once, as the volumes of an archive are")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "mapped_file_fixed_many.bin");
    write(path, "hello");
    scope (exit)
        remove(path);
    auto files = new MappedFile[300];
    scope (exit)
        foreach (ref file; files)
            file.close();
    foreach (ref file; files)
        file = MappedFile.fixed(path);
    assert(cast(const(char)[]) files[$ - 1].data == "hello");
}

@("MappedFile.grow: takes the bytes written since, the bytes of before at the same place")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "mapped_file_grow.bin");
    write(path, "hello");
    scope (exit)
        remove(path);

    auto file = MappedFile(path);
    const before = file.data;
    assert(file.grow() == Growth.none, "nothing written");

    append(path, " world");
    assert(file.grow() == Growth.grew);
    assert(cast(const(char)[]) file.data == "hello world");
    assert(file.data.ptr == before.ptr && cast(const(char)[]) before == "hello");

    // Past the pages mapped at first
    auto more = new ubyte[](3 * 65_536 + 7);
    more[] = 'x';
    append(path, more);
    assert(file.grow() == Growth.grew);
    assert(file.data.length == 11 + more.length && file.data.ptr == before.ptr);
    assert(file.data[$ - 1] == 'x' && file.data[11] == 'x');
    assert(!file.lost);
}

version (Posix)
@("MappedFile.grow: maps a step ahead at once, not a piece at every grow, and past the step anew")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "mapped_file_grow_step.bin");
    write(path, "");
    scope (exit)
        remove(path);

    auto file = MappedFile(path);
    append(path, "first\n");
    assert(file.grow() == Growth.grew);
    const mapped = file._mapped;
    assert(mapped >= growStep, "a step ahead of the file");
    assert(file.data.length == 6, "data() is what the file has, not what is mapped");
    foreach (i; 0 .. 1000)
    {
        append(path, "more\n");
        assert(file.grow() == Growth.grew);
    }
    assert(file._mapped == mapped, "the step took them all: no map of its own for each");
    assert(file.data.length == 6 + 5000 && cast(const(char)[]) file.data[$ - 5 .. $] == "more\n");

    auto big = new ubyte[](growStep);
    big[] = 'x';
    append(path, big);
    assert(file.grow() == Growth.grew);
    assert(file._mapped > mapped && file._mapped >= file.data.length, "past the step: mapped anew");
    assert(file.data[$ - 1] == 'x' && file.data[5005] == '\n' && !file.lost);
}

@("MappedFile.grow: an empty file that gets its first bytes")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "mapped_file_grow_empty.bin");
    write(path, "");
    scope (exit)
        remove(path);

    auto file = MappedFile(path);
    assert(file.data.length == 0);
    append(path, "first");
    assert(file.grow() == Growth.grew);
    assert(cast(const(char)[]) file.data == "first");
}

@("MappedFile.grow: a file made shorter is told, its data stays as long")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    // Small enough to be read, not mapped, on Windows: a mapped file can't be made
    // shorter there
    auto path = buildPath(tempDir(), "mapped_file_grow_shrank.bin");
    write(path, "hello world");
    scope (exit)
        remove(path);

    auto file = MappedFile(path);
    rewrite(path, "hello");
    assert(file.grow() == Growth.shrank);
    assert(file.data.length == 11);
}


version (Posix)
{
    @("MappedFile: maps the content of a file")
    unittest
    {
        import std.file : remove, tempDir, write;
        import std.path : buildPath;

        auto path = buildPath(tempDir(), "mapped_file_content.bin");
        write(path, "hello");
        scope (exit)
            remove(path);

        auto file = MappedFile(path);
        assert(cast(const(char)[]) file.data == "hello");
        assert(!file.lost);
    }

    @("MappedFile: an empty file maps to an empty range")
    unittest
    {
        import std.file : remove, tempDir, write;
        import std.path : buildPath;

        auto path = buildPath(tempDir(), "mapped_file_empty.bin");
        write(path, "");
        scope (exit)
            remove(path);

        auto file = MappedFile(path);
        assert(file.data.length == 0 && !file.lost);
    }

    @("MappedFile: a missing file throws")
    unittest
    {
        import std.exception : assertThrown;

        assertThrown(MappedFile("/nonexistent/mapped_file.bin"));
    }

    @("MappedFile: a read after the storage is gone reads zeros and marks the file lost")
    unittest
    {
        import core.sys.posix.unistd : truncate;
        import std.file : remove, tempDir, write;
        import std.path : buildPath;
        import std.string : toStringz;

        // Truncating a mapped file makes its pages beyond the new end raise
        // SIGBUS, the same fault as a pulled disk
        auto path = buildPath(tempDir(), "mapped_file_lost.bin");
        auto content = new ubyte[](1024 * 1024);
        content[] = 0xAB;
        write(path, content);
        scope (exit)
            remove(path);

        auto file = MappedFile(path);
        assert(truncate(path.toStringz, 0) == 0);

        // Without the handler this read kills the process
        const value = (cast(const(ubyte)*) file.data.ptr)[content.length / 2];
        assert(value == 0, "the lost page reads as zeros");
        assert(file.lost, "the file is marked lost");

        file.close(); // unmapping a lost file is fine
        assert(!file.lost);
    }
}

@("MappedFile.readAt: the bytes of the file at any offset, as data() has them, fewer past its end")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto content = new ubyte[](300_000);
    foreach (i, ref b; content)
        b = cast(ubyte)(i * 7 + i / 251);
    const path = buildPath(tempDir(), "mapped_file_read_at.bin");
    write(path, content);
    scope (exit)
        remove(path);

    auto file = MappedFile(path);
    auto buffer = new ubyte[](70_000);
    assert(file.readAt(0, buffer) == buffer.length && buffer == content[0 .. 70_000]);
    assert(file.readAt(123_457, buffer) == buffer.length && buffer == content[123_457 .. 123_457 + 70_000]);
    assert(file.readAt(content.length - 100, buffer) == 100 && buffer[0 .. 100] == content[$ - 100 .. $],
        "fewer where the file ends");
    assert(file.readAt(content.length, buffer) == 0 && file.readAt(content.length + 5, buffer) == 0);
    assert(file.readAt(5, buffer[0 .. 0]) == 0, "nothing asked");
    assert(!file.lost);
}

@("MappedFile.readAt: a file that grew reads its new bytes, and a mapping with no descriptor reads as well")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "mapped_file_read_at_grow.bin");
    write(path, "one\n");
    scope (exit)
        remove(path);

    auto file = MappedFile(path);
    ubyte[8] buffer;
    assert(file.readAt(0, buffer[]) == 4 && buffer[0 .. 4] == cast(const(ubyte)[]) "one\n");
    append(path, "two\n");
    assert(file.readAt(4, buffer[]) == 0, "what isn't taken by grow() isn't there yet");
    assert(file.grow() == Growth.grew);
    assert(file.readAt(2, buffer[]) == 6 && buffer[0 .. 6] == cast(const(ubyte)[]) "e\ntwo\n");

    auto fixed = MappedFile.fixed(path); // no descriptor kept: it reads through the mapping
    assert(fixed.readAt(4, buffer[]) == 4 && buffer[0 .. 4] == cast(const(ubyte)[]) "two\n");
}

version (Posix)
@("MappedFile.readAt: a file whose storage is gone reads zeros there and is lost")
unittest
{
    import core.sys.posix.unistd : truncate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.string : toStringz;

    const path = buildPath(tempDir(), "mapped_file_read_at_lost.bin");
    auto content = new ubyte[](1024 * 1024);
    content[] = 0xAB;
    write(path, content);
    scope (exit)
        remove(path);

    auto file = MappedFile(path);
    auto buffer = new ubyte[](4096);
    assert(file.readAt(0, buffer) == 4096 && buffer[0] == 0xAB && !file.lost);
    assert(truncate(path.toStringz, 100_000) == 0);
    assert(file.readAt(50_000, buffer) == 4096 && buffer[0] == 0xAB && !file.lost, "what is there still reads");
    assert(file.readAt(98_000, buffer) == 4096, "as many bytes as asked, the missing ones zeros");
    assert(buffer[0 .. 2000] == content[98_000 .. 100_000], "what the file still has is read");
    foreach (b; buffer[2000 .. $])
        assert(b == 0, "the lost bytes read as zeros");
    assert(file.lost, "the file is marked lost");
    assert(file.readAt(500_000, buffer) == 4096 && buffer[0] == 0 && buffer[4095] == 0);
    assert(file.readAt(0, buffer) == 4096 && buffer[0] == 0xAB, "what the file keeps stays readable");
}

@("MappedFile.of: the room asked for, or the usual one when that much can't be had")
unittest
{
    import utils.anon_file : AnonFile, testFolder;
    import std.file : rmdirRecurse;

    const folder = testFolder("mapped_room");
    scope (exit)
        rmdirRecurse(folder);
    AnonFile spool;
    spool.create(folder);

    // A terabyte of addresses, nothing committed: an address space limit (ulimit -v, a kernel of
    // 39-bit addresses) gives the usual room instead
    auto asked = MappedFile.of(spool.handle, 1UL << 40);
    assert(asked.room == 1UL << 40 || asked.room == roomFor(0));
    auto small = MappedFile.of(spool.handle, 64 << 10);
    assert(small.room == 64 << 10);
    auto tooMuch = MappedFile.of(spool.handle, 1UL << 62);
    assert(tooMuch.room == roomFor(0), "more than the addresses there are: the usual room");
}

version (Windows)
@("MappedFile.dropHead: the private memory of the head goes in whole pages, the bytes after it stay")
unittest
{
    import core.sys.windows.windows : MEM_COMMIT, MEMORY_BASIC_INFORMATION, VirtualQuery;
    import utils.anon_file : AnonFile, testFolder;
    import std.file : rmdirRecurse;

    const folder = testFolder("mapped_drop");
    scope (exit)
        rmdirRecurse(folder);
    AnonFile spool;
    spool.create(folder);
    auto file = MappedFile.of(spool.handle); // empty: all it reads goes to private memory
    auto bytes = new ubyte[](1 << 20);
    bytes[] = 0xAB;
    spool.writeAt(0, bytes);
    file.grow();
    assert(file.data.length == bytes.length && file._viewLength == 0);

    const page = pageSize();
    const upTo = 3 * page + 10;
    file.dropHead(upTo);
    assert(file._dropped == 3 * page, "whole pages only");
    MEMORY_BASIC_INFORMATION info;
    assert(VirtualQuery(file.data.ptr, &info, info.sizeof) != 0 && info.State != MEM_COMMIT, "the head is given back");
    foreach (b; file.data[3 * page .. $])
        assert(b == 0xAB, "the page of the head cut in two stays, and all after it");
    file.dropHead(page); // before the last: nothing
    assert(file._dropped == 3 * page);
}

@("MappedFile.room: a file that may grow has room past its size, one that can't grow has none")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;

    const path = buildPath(tempDir(), "mapped_file_room_" ~ thisProcessID.to!string ~ ".bin");
    write(path, "one\n");
    scope (exit)
        remove(path);
    auto file = MappedFile(path);
    scope (exit)
        file.close();
    static if (size_t.sizeof >= 8)
        assert(file.room >= 4 + leastRoom, "room to grow for a file that is written");
}

@("MappedFile: no slot left in the table of the guard, an error for the user, the other files mapped still read")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import utils.tr_text : TrTextException;

    auto path = buildPath(tempDir(), "mapped_file_no_slot.bin");
    write(path, "hello");
    scope (exit)
        remove(path);
    auto files = new MappedFile[maxSlots + 1];
    scope (exit)
        foreach (ref file; files)
            file.close();
    TrTextException e;
    foreach (ref file; files)
    {
        try
            file = MappedFile.fixed(path);
        catch (TrTextException caught)
            e = caught;
        if (e !is null)
            break;
    }
    assert(e !is null, "an error for the user past the slots of the table");
    assert(cast(const(char)[]) files[0].data == "hello");
    // It was the slots: one let go is enough to map again
    files[1].close();
    files[1] = MappedFile.fixed(path);
    assert(cast(const(char)[]) files[1].data == "hello");
}
