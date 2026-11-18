//! divert: takes a file descriptor of the process for one writer alone and points it
//! elsewhere for everyone else. A process whose stdout is a protocol channel (the MCP adapter
//! over stdio) keeps a copy of descriptor 1 for the protocol and points descriptor 1 at
//! stderr: whatever else writes to stdout (any writeln, a library's own output) goes to the
//! log and can't break the protocol.
module utils.stdio_divert;

import std.stdio : File;

//! @brief Copies the descriptor `fd` for the caller alone, then points `fd` at what `to`
//! points at. What was buffered for `fd` is not written to the copy: it goes where `fd`
//! goes now, once flushed. On Windows the copy is in binary mode (no "\r\n" for "\n").
//! @returns the copy, writing where `fd` wrote before
//! @throws ErrnoException if a descriptor can't be copied
File divert(int fd, int to)
{
    import std.exception : errnoEnforce;

    const copy = dup(fd);
    errnoEnforce(copy >= 0, "can't copy the descriptor");
    errnoEnforce(dup2(to, fd) >= 0, "can't point the descriptor elsewhere");
    binaryMode(copy);
    File file;
    file.fdopen(copy, "wb");
    return file;
}

//! @brief Sets the descriptor `fd` to binary mode: no "\r\n" for "\n" on Windows; nothing
//! elsewhere
void binaryMode(int fd)
{
    version (Windows)
    {
        enum _O_BINARY = 0x8000;
        _setmode(fd, _O_BINARY);
    }
}

version (Windows)
{
    private extern (C) nothrow @nogc
    {
        int _dup(int fd);
        int _dup2(int fd, int to);
        int _setmode(int fd, int mode);
    }

    private alias dup = _dup;
    private alias dup2 = _dup2;
}
else
    private import core.sys.posix.unistd : dup, dup2;

version (unittest)
{
    import core.stdc.stdio : fileno;

    private string tempPath(string name)
    {
        import std.conv : to;
        import std.file : tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;

        return buildPath(tempDir, "stdio_divert_" ~ name ~ "_" ~ thisProcessID.to!string);
    }
}

@("divert: the copy writes where the descriptor wrote, the descriptor where the other one does")
unittest
{
    import std.file : readText, remove;

    const before = tempPath("before"), after = tempPath("after");
    auto a = File(before, "wb"), b = File(after, "wb");
    scope (exit)
    {
        remove(before);
        remove(after);
    }
    a.write("buffered "); // not flushed: it goes where the descriptor goes later
    auto channel = divert(fileno(a.getFP), fileno(b.getFP));
    channel.write("protocol\n");
    channel.flush();
    a.write("log\n");
    a.close();
    b.close();
    channel.close();
    assert(readText(before) == "protocol\n", readText(before));
    assert(readText(after) == "buffered log\n", "the descriptor and its buffer went to the other file: " ~ readText(after));
}
