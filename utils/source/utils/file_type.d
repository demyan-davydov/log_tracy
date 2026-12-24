//! The type of a file by its first bytes and its name: what a file sent in a log is (a picture, a
//! text, an archive...), to show it and to tell it in the list. By the signature of its first bytes
//! (they tell the truth: a PNG named .txt is a PNG), else by the extension of its name, else binary.
//! Knows nothing of logs. Sciter-free.
module utils.file_type;

//! What can be done with a file of a type: shown as a picture, read as a text, or neither
enum FileKind
{
    binary,
    image,
    text,
    audio,
    video,
    archive,
    document,
}

//! The type of a file
struct FileType
{
    string id; // "png", "tar.lz4", "json", "text", "binary"...: stable, the script tells it in words
    FileKind kind;
    string extension; // of its name, a compound one whole ("tar.lz4"): "" if none
}

//! @brief The type of the file named `name` whose first bytes are `head` (as many as there are: a
//! packet, empty if none came yet)
FileType fileTypeOf(const(ubyte)[] head, string name)
{
    const ext = extensionOf(name);
    auto type = bySignature(head, ext);
    if (type.id.length == 0)
        type = byExtension(ext);
    if (type.id.length == 0 && head.length && looksLikeText(head))
        type = FileType("text", FileKind.text);
    if (type.id.length == 0)
        type = FileType("binary", FileKind.binary);
    type.extension = ext;
    return type;
}

//! The compressions: the extension before theirs belongs to the name's extension too (.tar.gz, .txt.gz)
private immutable string[] compressions = ["gz", "bz2", "xz", "lz4", "zst", "lzma", "z", "lz"];

//! The extension of `name` (without its folders), lower case, a compound one whole; "" if none
private string extensionOf(string name)
{
    import std.algorithm : canFind;
    import std.array : split;
    import std.string : toLower;

    size_t from = 0;
    foreach (i, c; name)
        if (c == '/' || c == '\\')
            from = i + 1;
    auto parts = name[from .. $].toLower.split(".");
    // parts[0] is the name before its first dot: empty for ".profile", which has no extension
    if (parts.length < 2 || (parts.length == 2 && parts[0].length == 0))
        return "";
    const last = parts[$ - 1];
    if (parts.length >= 3 && compressions.canFind(last) && !(parts.length == 3 && parts[0].length == 0))
        return parts[$ - 2] ~ "." ~ last;
    return last;
}

//! A Matroska file (EBML) as WebM or MKV, by the DocType of its header: its element 42 82, a size of
//! one byte (80 | length), the text. With no DocType in the first bytes: by `ext`, else MKV
private string matroskaId(const(ubyte)[] h, string ext)
{
    enum headerScan = 64; // the EBML header of ffmpeg and mkvmerge puts the DocType within it
    const scan = h.length < headerScan ? h : h[0 .. headerScan];
    foreach (i; 4 .. scan.length >= 3 ? scan.length - 2 : 4)
    {
        if (scan[i] != 0x42 || scan[i + 1] != 0x82 || (scan[i + 2] & 0x80) == 0)
            continue;
        const length = scan[i + 2] & 0x7F, from = i + 3;
        if (from + length > h.length)
            break;
        const docType = cast(const(char)[]) h[from .. from + length];
        if (docType == "webm")
            return "webm";
        if (docType == "matroska")
            return "mkv";
        break;
    }
    return ext == "webm" ? "webm" : "mkv";
}

//! The type the first bytes tell, id "" if none; `ext`: of the name (a compressed tar by it)
private FileType bySignature(const(ubyte)[] h, string ext)
{
    bool at(size_t offset, string sig)
    {
        return h.length >= offset + sig.length && h[offset .. offset + sig.length] == cast(const(ubyte)[]) sig;
    }

    FileType compressed(string id)
    {
        const tar = ext == "tar." ~ id || id == "gz" && ext == "tgz";
        return FileType(tar ? "tar." ~ id : id, FileKind.archive);
    }

    // A UTF-16 text by its BOM, before an MP3 frame: FF FE would be one
    if (at(0, "\xFF\xFE") || at(0, "\xFE\xFF"))
        return FileType("text", FileKind.text);
    if (at(0, "\x89PNG\r\n\x1A\n"))
        return FileType("png", FileKind.image);
    if (at(0, "\xFF\xD8\xFF"))
        return FileType("jpeg", FileKind.image);
    if (at(0, "GIF87a") || at(0, "GIF89a"))
        return FileType("gif", FileKind.image);
    if (at(0, "RIFF") && at(8, "WEBP"))
        return FileType("webp", FileKind.image);
    if (at(0, "RIFF") && at(8, "WAVE"))
        return FileType("wav", FileKind.audio);
    if (at(0, "BM") && h.length >= 18 && isBmpHeader(h[14]) && h[15] == 0 && h[16] == 0 && h[17] == 0)
        return FileType("bmp", FileKind.image);
    if (at(0, "OggS"))
        return FileType("ogg", FileKind.audio);
    if (at(0, "fLaC"))
        return FileType("flac", FileKind.audio);
    if (at(0, "ID3") || (h.length >= 2 && h[0] == 0xFF && (h[1] & 0xE0) == 0xE0 && (h[1] & 0x06) != 0))
        return FileType("mp3", FileKind.audio);
    if (at(4, "ftyp"))
    {
        if (at(8, "qt  "))
            return FileType("mov", FileKind.video);
        if (at(8, "M4A ") || at(8, "M4B "))
            return FileType("m4a", FileKind.audio);
        return FileType("mp4", FileKind.video);
    }
    if (at(0, "\x1A\x45\xDF\xA3"))
        return FileType(matroskaId(h, ext), FileKind.video);
    if (at(0, "%PDF-"))
        return FileType("pdf", FileKind.document);
    if (at(0, "PK\x03\x04"))
        return FileType("zip", FileKind.archive);
    if (at(0, "7z\xBC\xAF\x27\x1C"))
        return FileType("7z", FileKind.archive);
    if (at(0, "Rar!\x1A\x07"))
        return FileType("rar", FileKind.archive);
    if (at(0, "\x1F\x8B"))
        return compressed("gz");
    if (at(0, "\xFD7zXZ\x00"))
        return compressed("xz");
    if (at(0, "\x28\xB5\x2F\xFD"))
        return compressed("zst");
    if (at(0, "\x04\x22\x4D\x18"))
        return compressed("lz4");
    if (at(0, "BZh"))
        return compressed("bz2");
    if (at(257, "ustar"))
        return FileType("tar", FileKind.archive);
    if (at(0, "\x7FELF") && h.length >= 18)
    {
        const type = h[5] == 2 ? h[16] << 8 | h[17] : h[17] << 8 | h[16]; // big- or little-endian
        return FileType(type == 4 ? "core" : "elf", FileKind.binary);
    }
    if (at(0, "SQLite format 3\x00"))
        return FileType("sqlite", FileKind.binary);
    // Markup, at the start of a text (after a BOM, spaces)
    const text = textStart(h);
    if (startsWithAny(text, ["<svg"]) || (startsWithAny(text, ["<?xml"]) && contains(text, "<svg")))
        return FileType("svg", FileKind.image);
    if (startsWithAny(text, ["<?xml"]))
        return FileType("xml", FileKind.text);
    if (startsWithAny(text, ["<!doctype html", "<html"]))
        return FileType("html", FileKind.text);
    return FileType.init;
}

//! The size of the info header of a BMP: of the versions there are
private bool isBmpHeader(ubyte size) pure nothrow @nogc
{
    return size == 12 || size == 40 || size == 52 || size == 56 || size == 64 || size == 108 || size == 124;
}

//! The first bytes as text: without a UTF-8 BOM and the white space before it, 512 of them at most
//! (a slice, no copy: the list asks it of every file at each of its reads)
private const(ubyte)[] textStart(const(ubyte)[] h) pure nothrow @nogc
{
    import std.ascii : isWhite;

    size_t i = h.length >= 3 && h[0] == 0xEF && h[1] == 0xBB && h[2] == 0xBF ? 3 : 0;
    while (i < h.length && isWhite(h[i]))
        ++i;
    return h[i .. h.length < i + 512 ? h.length : i + 512];
}

//! `text` at `at` is `what` (lower case), in any case of ASCII
private bool matchesAt(const(ubyte)[] text, size_t at, string what) pure nothrow @nogc
{
    import std.ascii : toLower;

    if (text.length < at + what.length)
        return false;
    foreach (k, c; what)
        if (toLower(cast(char) text[at + k]) != c)
            return false;
    return true;
}

private bool startsWithAny(const(ubyte)[] text, const string[] heads) pure nothrow @nogc
{
    foreach (head; heads)
        if (matchesAt(text, 0, head))
            return true;
    return false;
}

private bool contains(const(ubyte)[] text, string what) pure nothrow @nogc
{
    foreach (at; 0 .. text.length)
        if (matchesAt(text, at, what))
            return true;
    return false;
}

//! The type the extension of a name tells, id "" if none
private FileType byExtension(string ext)
{
    import std.algorithm : canFind;
    import std.string : lastIndexOf;

    switch (ext)
    {
    case "png":
        return FileType("png", FileKind.image);
    case "jpg", "jpeg":
        return FileType("jpeg", FileKind.image);
    case "gif", "webp", "bmp", "svg":
        return FileType(ext, FileKind.image);
    case "wav", "mp3", "ogg", "opus", "flac", "m4a", "aac":
        return FileType(ext == "opus" ? "ogg" : ext, FileKind.audio);
    case "mp4", "mov", "webm", "mkv", "avi":
        return FileType(ext, FileKind.video);
    case "pdf":
        return FileType("pdf", FileKind.document);
    case "zip", "tar", "7z", "rar":
        return FileType(ext, FileKind.archive);
    case "tgz":
        return FileType("tar.gz", FileKind.archive);
    case "json", "xml", "csv", "html":
        return FileType(ext, FileKind.text);
    case "htm":
        return FileType("html", FileKind.text);
    case "txt", "log", "md", "ini", "cfg", "conf", "yaml", "yml", "sh", "py", "c", "h", "cpp", "d", "js":
        return FileType("text", FileKind.text);
    default:
        break;
    }
    // A compressed file: by its compression (a compressed tar: whole)
    const dot = ext.lastIndexOf('.');
    const last = dot < 0 ? ext : ext[dot + 1 .. $];
    if (compressions.canFind(last))
        return FileType(ext.length > last.length && ext[0 .. dot] == "tar" ? ext : last, FileKind.archive);
    return FileType.init;
}

//! The first bytes are a text: a UTF-16 BOM, or UTF-8 (a character cut by their end too) with no
//! NUL and few other controls
private bool looksLikeText(const(ubyte)[] h)
{
    import utils.utf : isUtf8, utf8CutTail;

    if (h.length >= 2 && ((h[0] == 0xFF && h[1] == 0xFE) || (h[0] == 0xFE && h[1] == 0xFF)))
        return true;
    size_t controls = 0;
    foreach (b; h)
    {
        if (b == 0)
            return false;
        if (b < 0x20 && b != '\t' && b != '\n' && b != '\r' && b != 0x1B && b != '\f')
            ++controls;
    }
    if (controls * 50 > h.length) // more than 2%
        return false;
    const text = cast(const(char)[]) h;
    return isUtf8(text[0 .. $ - utf8CutTail(text)]); // a character cut by the end of the bytes left out
}

version (unittest)
{
    private const(ubyte)[] bytes(string s)
    {
        return cast(const(ubyte)[]) s;
    }
}

@("fileTypeOf: pictures by their signatures")
unittest
{
    assert(fileTypeOf(cast(const(ubyte)[]) x"89504E470D0A1A0A0000000D", "a.png") == FileType("png", FileKind.image, "png"));
    assert(fileTypeOf(cast(const(ubyte)[]) x"FFD8FFE000104A464946", "a.jpg").id == "jpeg");
    assert(fileTypeOf(bytes("GIF89a\x01\x00"), "a.gif").id == "gif");
    assert(fileTypeOf(bytes("RIFF\x10\x00\x00\x00WEBPVP8 "), "a.webp") == FileType("webp", FileKind.image, "webp"));
    assert(fileTypeOf(bytes("BM\x36\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00\x00"), "a.bmp").id == "bmp");
    assert(fileTypeOf(bytes("<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\"/>"), "v.svg").id == "svg");
    assert(fileTypeOf(bytes("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\"/>"), "v").kind == FileKind.image);
}

@("fileTypeOf: sound and video by their signatures")
unittest
{
    assert(fileTypeOf(bytes("RIFF\x24\x00\x00\x00WAVEfmt "), "a.wav") == FileType("wav", FileKind.audio, "wav"));
    assert(fileTypeOf(bytes("OggS\x00\x02"), "a.opus").id == "ogg");
    assert(fileTypeOf(bytes("fLaC\x00\x00\x00\x22"), "a.flac").id == "flac");
    assert(fileTypeOf(bytes("ID3\x04\x00"), "a.mp3").id == "mp3");
    assert(fileTypeOf(cast(const(ubyte)[]) x"FFFB9064", "a.mp3").id == "mp3", "a frame with no tag");
    assert(fileTypeOf(bytes("\x00\x00\x00\x20ftypisom"), "a.mp4") == FileType("mp4", FileKind.video, "mp4"));
    assert(fileTypeOf(bytes("\x00\x00\x00\x14ftypqt  "), "a.mov").id == "mov");
    assert(fileTypeOf(bytes("\x00\x00\x00\x1CftypM4A "), "a.m4a") == FileType("m4a", FileKind.audio, "m4a"));
    assert(fileTypeOf(cast(const(ubyte)[]) x"1A45DFA39F4286", "a.webm").id == "webm");
}

@("fileTypeOf: Matroska and WebM told apart by the DocType of their EBML header")
unittest
{
    // The headers ffmpeg writes: EBML ... DocType (42 82, its size, the text) ...
    const mkv = cast(const(ubyte)[]) x"1A45DFA3A3428681014287F7810142F2810442F381084282886D6174726F736B61428781";
    const webm = cast(const(ubyte)[]) x"1A45DFA39F428681014287F7810142F2810442F381084282847765626D428781";
    assert(fileTypeOf(mkv, "clip.mkv") == FileType("mkv", FileKind.video, "mkv"));
    assert(fileTypeOf(mkv, "clip.webm").id == "mkv", "the bytes over the name");
    assert(fileTypeOf(webm, "clip.mkv").id == "webm", "the bytes over the name");
    assert(fileTypeOf(cast(const(ubyte)[]) x"1A45DFA3", "clip.mkv").id == "mkv", "no DocType: by the name");
    assert(fileTypeOf(cast(const(ubyte)[]) x"1A45DFA3", "clip").id == "mkv", "no DocType, no name: Matroska");
    assert(fileTypeOf(cast(const(ubyte)[]) x"1A45DFA3A34282FF", "clip.webm").id == "webm", "a DocType cut short");
}

@("fileTypeOf: archives and compressed files; a compressed tar by its name too")
unittest
{
    assert(fileTypeOf(bytes("PK\x03\x04\x14\x00"), "a.zip") == FileType("zip", FileKind.archive, "zip"));
    assert(fileTypeOf(cast(const(ubyte)[]) x"1F8B0800", "log.txt.gz") == FileType("gz", FileKind.archive, "txt.gz"));
    assert(fileTypeOf(cast(const(ubyte)[]) x"1F8B0800", "a.tar.gz") == FileType("tar.gz", FileKind.archive, "tar.gz"));
    assert(fileTypeOf(cast(const(ubyte)[]) x"FD377A585A00", "a.tar.xz").id == "tar.xz");
    assert(fileTypeOf(cast(const(ubyte)[]) x"28B52FFD", "a.tar.zst").id == "tar.zst");
    assert(fileTypeOf(cast(const(ubyte)[]) x"04224D18", "trigger_CAN.tar.lz4") == FileType("tar.lz4", FileKind.archive, "tar.lz4"));
    assert(fileTypeOf(bytes("BZh91AY"), "a.bz2").id == "bz2");
    auto tar = new ubyte[](512);
    tar[257 .. 262] = cast(const(ubyte)[]) "ustar";
    assert(fileTypeOf(tar, "bundle.tar") == FileType("tar", FileKind.archive, "tar"));
}

@("fileTypeOf: a 7z, a RAR and an SQLite database by their signatures, whatever their names")
unittest
{
    assert(fileTypeOf(cast(const(ubyte)[]) x"377ABCAF271C0004", "dump.log") == FileType("7z", FileKind.archive, "log"));
    assert(fileTypeOf(bytes("Rar!\x1A\x07\x01\x00"), "dump").id == "rar", "RAR 5");
    assert(fileTypeOf(bytes("Rar!\x1A\x07\x00"), "dump").id == "rar", "RAR 4");
    assert(fileTypeOf(bytes("SQLite format 3\x00\x10\x00"), "state") == FileType("sqlite", FileKind.binary, ""));
}

@("fileTypeOf: a .tgz is a tar.gz, by its first bytes and with no packet yet")
unittest
{
    assert(fileTypeOf(null, "logs.tgz") == FileType("tar.gz", FileKind.archive, "tgz"));
    assert(fileTypeOf(cast(const(ubyte)[]) x"1F8B0800", "logs.tgz") == FileType("tar.gz", FileKind.archive, "tgz"));
}

@("fileTypeOf: a PDF, an ELF core dump and another ELF")
unittest
{
    assert(fileTypeOf(bytes("%PDF-1.4\n"), "r.pdf") == FileType("pdf", FileKind.document, "pdf"));
    auto core = new ubyte[](64);
    core[0 .. 4] = cast(const(ubyte)[]) "\x7FELF";
    core[5] = 1; // little-endian
    core[16] = 4; // ET_CORE
    assert(fileTypeOf(core, "core.worker3").id == "core");
    core[16] = 2; // ET_EXEC
    assert(fileTypeOf(core, "worker").id == "elf");
    assert(fileTypeOf(core, "worker").kind == FileKind.binary);
}

@("fileTypeOf: texts: by their content, their markup and their name")
unittest
{
    assert(fileTypeOf(bytes("2026-11-20 heartbeat user=alice Привет\n"), "log.txt") == FileType("text", FileKind.text, "txt"));
    assert(fileTypeOf(bytes("no extension, plain text\n"), "no-extension") == FileType("text", FileKind.text, ""));
    assert(fileTypeOf(bytes("{\n  \"a\": 1\n}\n"), "config.json") == FileType("json", FileKind.text, "json"));
    assert(fileTypeOf(bytes("<?xml version=\"1.0\"?>\n<settings/>"), "s.xml").id == "xml");
    assert(fileTypeOf(bytes("<!doctype html>\n<html></html>"), "p.html").id == "html");
    assert(fileTypeOf(bytes("time,ecu\n0.1,ECU1\n"), "m.csv").id == "csv");
    assert(fileTypeOf(bytes("\xEF\xBB\xBFwith a BOM\n"), "a.txt").kind == FileKind.text);
    assert(fileTypeOf(bytes("\xFF\xFEt\x00e\x00x\x00t\x00"), "a.log").kind == FileKind.text, "UTF-16 by its BOM");
    assert(fileTypeOf(bytes("text cut in the middle of \xD0"), "a.txt").kind == FileKind.text, "a character cut by the packet");
    assert(fileTypeOf(bytes("text cut in the middle of \xE5\xA5"), "a.dat").kind == FileKind.text, "two bytes of three");
    assert(fileTypeOf(bytes("a byte that starts nothing at the end \x80"), "a.dat").kind == FileKind.binary,
        "not UTF-8, nor a character cut (utils/utf.utf8CutTail)");
}

@("fileTypeOf: the signature wins over the name; no signature: the name; neither: binary")
unittest
{
    assert(fileTypeOf(cast(const(ubyte)[]) x"89504E470D0A1A0A", "png-named-as-text.txt") == FileType("png", FileKind.image, "txt"));
    assert(fileTypeOf(null, "a.png") == FileType("png", FileKind.image, "png"), "no packet yet: by its name");
    assert(fileTypeOf(null, "a.tar.lz4").id == "tar.lz4");
    assert(fileTypeOf(cast(const(ubyte)[]) x"00FF10E2A70033", "unknown.bin") == FileType("binary", FileKind.binary, "bin"));
    assert(fileTypeOf(cast(const(ubyte)[]) x"00FF10E2A70033", "") == FileType("binary", FileKind.binary, ""));
    assert(fileTypeOf(bytes("text\x00with a NUL"), "a.dat").kind == FileKind.binary);
    assert(fileTypeOf(null, "C:\\logs\\a.JPG").id == "jpeg", "a Windows path, any case");
}
