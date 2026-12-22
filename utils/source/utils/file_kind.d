//! fileKind: what kind of file some bytes are, in English for a model to read ("LZ4
//! archive", "PNG image"; the window would show them through trText): by the magic bytes of
//! its start, else by the extension of its name. Common kinds only; whether a file is a log some format reads is formats' question
//! (formats/registry.detectFormat), not this one's.
module utils.file_kind;

//! The bytes of its start fileKind looks at, at most
enum size_t fileKindHead = 512;

//! @returns the kind of the file whose first bytes are `head` (fileKindHead of them, fewer
//!   for a shorter file) and whose name is `name` (a path too); null if neither tells
string fileKind(const(ubyte)[] head, const(char)[] name) pure nothrow @safe
{
    if (const kind = magicKind(head))
        return kind;
    return extensionKind(name);
}

// The kind of the file whose first bytes are `head`, by their magic bytes only; null if
// they tell none
private string magicKind(const(ubyte)[] head) pure nothrow @safe
{
    static struct Magic
    {
        size_t at;
        immutable(ubyte)[] bytes;
        string kind;
    }

    static immutable Magic[] magics = [
        Magic(0, [0x04, 0x22, 0x4D, 0x18], "LZ4 archive"),
        Magic(0, [0x1F, 0x8B], "gzip archive"),
        Magic(0, ['P', 'K', 0x03, 0x04], "zip archive"),
        Magic(0, [0xFD, '7', 'z', 'X', 'Z', 0x00], "xz archive"),
        Magic(0, [0x28, 0xB5, 0x2F, 0xFD], "zstd archive"),
        Magic(0, ['B', 'Z', 'h'], "bzip2 archive"),
        Magic(0, ['7', 'z', 0xBC, 0xAF, 0x27, 0x1C], "7z archive"),
        Magic(257, ['u', 's', 't', 'a', 'r'], "tar archive"),
        Magic(0, [0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A], "PNG image"),
        Magic(0, [0xFF, 0xD8, 0xFF], "JPEG image"),
        Magic(0, ['G', 'I', 'F', '8'], "GIF image"),
        Magic(0, ['%', 'P', 'D', 'F', '-'], "PDF document"),
        Magic(0, [0x7F, 'E', 'L', 'F'], "ELF file (a program, a library or a core dump)"),
        Magic(0, cast(immutable(ubyte)[]) "SQLite format 3\0", "SQLite database"),
    ];
    foreach (ref m; magics)
        if (head.length >= m.at + m.bytes.length && head[m.at .. m.at + m.bytes.length] == m.bytes)
            return m.kind;
    return null;
}

// The kind of a file by the extension of its name, null if unknown
private string extensionKind(const(char)[] name) pure nothrow @safe
{
    static immutable string[2][] extensions = [
        ["lz4", "LZ4 archive"], ["gz", "gzip archive"], ["tgz", "gzip archive"], ["zip", "zip archive"],
        ["xz", "xz archive"], ["zst", "zstd archive"], ["bz2", "bzip2 archive"], ["7z", "7z archive"],
        ["tar", "tar archive"], ["png", "PNG image"], ["jpg", "JPEG image"], ["jpeg", "JPEG image"],
        ["gif", "GIF image"], ["pdf", "PDF document"], ["json", "JSON text"], ["csv", "CSV text"],
        ["xml", "XML text"], ["txt", "text"], ["log", "text"], ["wav", "WAV audio"], ["mp3", "MP3 audio"],
    ];
    size_t dot = name.length;
    while (dot > 0 && name[dot - 1] != '.' && name[dot - 1] != '/' && name[dot - 1] != '\\')
        --dot;
    if (dot == 0 || name[dot - 1] != '.')
        return null;
    const extension = name[dot .. $];
    foreach (ref e; extensions)
        if (extension.length == e[0].length && equalsLower(extension, e[0]))
            return e[1];
    return null;
}

// `text` is `lower` in any case of ASCII letters
private bool equalsLower(const(char)[] text, string lower) pure nothrow @nogc @safe
{
    foreach (i, c; text)
        if ((c >= 'A' && c <= 'Z' ? cast(char)(c + 32) : c) != lower[i])
            return false;
    return true;
}

@("fileKind: by the magic bytes of the start")
unittest
{
    assert(fileKind([0x04, 0x22, 0x4D, 0x18, 0x64], "x") == "LZ4 archive");
    assert(fileKind([0x1F, 0x8B, 0x08], "x") == "gzip archive");
    assert(fileKind(cast(const(ubyte)[]) "PK\x03\x04rest", "x") == "zip archive");
    assert(fileKind([0xFD, '7', 'z', 'X', 'Z', 0x00], "x") == "xz archive");
    assert(fileKind([0x28, 0xB5, 0x2F, 0xFD], "x") == "zstd archive");
    assert(fileKind(cast(const(ubyte)[]) "BZh9", "x") == "bzip2 archive");
    assert(fileKind(['7', 'z', 0xBC, 0xAF, 0x27, 0x1C], "x") == "7z archive");
    assert(fileKind([0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A], "x") == "PNG image");
    assert(fileKind([0xFF, 0xD8, 0xFF, 0xE0], "x") == "JPEG image");
    assert(fileKind(cast(const(ubyte)[]) "GIF89a", "x") == "GIF image");
    assert(fileKind(cast(const(ubyte)[]) "%PDF-1.7", "x") == "PDF document");
    import std.algorithm : startsWith;

    assert(fileKind([0x7F, 'E', 'L', 'F', 2], "x").startsWith("ELF"));
    assert(fileKind(cast(const(ubyte)[]) "SQLite format 3\0", "x") == "SQLite database");

    auto tar = new ubyte[512];
    tar[257 .. 262] = cast(const(ubyte)[]) "ustar";
    assert(fileKind(tar, "x") == "tar archive");
}

@("fileKind: the magic bytes first, then the extension of the name, any case, a path too")
unittest
{
    assert(fileKind([0x04, 0x22, 0x4D, 0x18], "trace.txt") == "LZ4 archive", "the bytes say more than the name");
    assert(fileKind(cast(const(ubyte)[]) "{\"a\": 1}", "/var/log/state.JSON") == "JSON text");
    assert(fileKind(null, "C:\\dumps\\x.csv") == "CSV text");
    assert(fileKind(cast(const(ubyte)[]) "hello", "notes.txt") == "text");
    assert(fileKind(cast(const(ubyte)[]) "hello", "archive.tar.lz4") == "LZ4 archive", "by the last extension");
    assert(magicKind(cast(const(ubyte)[]) "hello") is null && magicKind([0x1F, 0x8B]) == "gzip archive");
}

@("fileKind: nothing known, short bytes")
unittest
{
    assert(fileKind(null, "") is null);
    assert(fileKind([0x04, 0x22], "x") is null, "too short for its magic");
    assert(fileKind([1, 2, 3, 4], "data.bin") is null);
    assert(fileKind(new ubyte[100], "noext") is null, "no tar magic before 257");
}
