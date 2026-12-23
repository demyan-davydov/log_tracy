//! What a file sent in a log is, by its first bytes and its name: AttachmentKind, its type (utils/file_type, as the
//! window shows it) in English for a model to read ("LZ4 archive"), whether it is an archive (one
//! file compressed by gzip is none: utils/archive reads it as the log it holds)
//! and the id of the format that reads it as a log by its structure (formats/registry.detectStructuredFormat):
//! a hint, an opening detects the format of the whole head anew.
module domain.attachment_kind;

import domain.attachments : Attachment;
import utils.file_type : FileKind, FileType, fileTypeOf;

//! The bytes of the start of a file AttachmentKind looks at: enough for the kinds and most formats
enum size_t attachmentKindHead = 4096;

//! What a file sent in a log is
struct AttachmentKind
{
    string kind; //!< "LZ4 archive", "PNG image": null if unknown
    bool archive; //!< an archive of files (tar, zip, a tar compressed...) or a compression openLog reads not (LZ4...):
                  //!< not a log. One file compressed by gzip is none: openLog reads it
    string logFormat; //!< the id of the format that reads it as a log by its structure, null if none

    //! @param head - the first bytes of `a` (attachmentKindHead at most), none if they can't be read
    this(in Attachment a, const(ubyte)[] head)
    {
        import formats.registry : detectStructuredFormat;
        import utils.archive.archive : ArchiveKind, archiveKindOf;

        const type = fileTypeOf(head, a.name);
        kind = kindText(type);
        archive = type.kind == FileKind.archive && archiveKindOf(head) != ArchiveKind.gz;
        if (auto format = detectStructuredFormat(a.name, head))
            logFormat = format.info.id;
    }
}

// The type of a file in English: "LZ4 archive", "PNG image"; null if unknown. A type without a name here is told by its
// id, as the window tells it
private string kindText(in FileType type)
{
    import std.algorithm.searching : startsWith;
    import std.string : toUpper;

    const upper = type.id.toUpper;
    final switch (type.kind)
    {
    case FileKind.image:
        return upper ~ " image";
    case FileKind.audio:
        return upper ~ " audio";
    case FileKind.video:
        return upper ~ " video";
    case FileKind.document:
        return upper ~ " document";
    case FileKind.text:
        return type.id == "text" ? "text" : upper ~ " text";
    case FileKind.archive:
        return compressionName(type.id.startsWith("tar.") ? type.id["tar.".length .. $] : type.id) ~ " archive";
    case FileKind.binary:
        switch (type.id)
        {
        case "binary":
            return null;
        case "elf":
            return "ELF file (a program or a library)";
        case "core":
            return "ELF core dump";
        case "sqlite":
            return "SQLite database";
        default:
            return upper ~ " file";
        }
    }
}

// The archive or the compression `id` of utils/file_type as it is usually written
private string compressionName(string id) pure nothrow @nogc @safe
{
    switch (id)
    {
    case "gz":
        return "gzip";
    case "bz2":
        return "bzip2";
    case "zst":
        return "zstd";
    case "lz4":
        return "LZ4";
    case "lzma":
        return "LZMA";
    case "rar":
        return "RAR";
    default:
        return id; // zip, tar, xz, 7z
    }
}

@("AttachmentKind: an archive by its magic bytes, a DLT log by its structure, a picture, nothing known")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;

    Attachment a;
    a.name = "logs/a.tar.lz4";
    const lz4 = AttachmentKind(a, [0x04, 0x22, 0x4D, 0x18, 5, 6, 7]);
    assert(lz4.kind == "LZ4 archive" && lz4.archive && lz4.logFormat is null);

    a.name = "inner.dlt";
    const dlt = AttachmentKind(a, buildDltMessage());
    assert(dlt.logFormat == "dlt" && !dlt.archive, "the id of the format, not its name");

    a.name = "shot.png";
    const png = AttachmentKind(a, cast(const(ubyte)[]) "\x89PNG\r\n\x1A\n\0\0\0\0");
    assert(png.kind == "PNG image" && !png.archive && png.logFormat is null);

    a.name = "";
    const none = AttachmentKind(a, null);
    assert(none.kind is null && !none.archive && none.logFormat is null, "no head, no name");
}

@("AttachmentKind: one file compressed by gzip is no archive (openLog reads it); a tar in a gzip or a zip is")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import utils.archive.samples : gzipped, tarEnd, tarMember, zipOf;

    Attachment a;
    a.name = "trace.dlt.gz";
    const gz = AttachmentKind(a, gzipped(buildDltMessage() ~ buildDltMessage()));
    assert(!gz.archive && gz.kind.length, "a log compressed: opened as a log");
    a.name = "bundle.tar.gz";
    assert(AttachmentKind(a, gzipped(tarMember("a.log", cast(const(ubyte)[]) "one\n") ~ tarEnd)).archive);
    a.name = "logs.zip";
    assert(AttachmentKind(a, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"])).archive);
}

@("AttachmentKind: the kind in words by the bytes, else by the name; a compressed tar by its compression")
unittest
{
    string kindOf(string name, const(char)[] head)
    {
        Attachment a;
        a.name = name;
        return AttachmentKind(a, cast(const(ubyte)[]) head).kind;
    }

    assert(kindOf("x", "\x1F\x8B\x08") == "gzip archive" && kindOf("a.tar.gz", "\x1F\x8B\x08") == "gzip archive");
    assert(kindOf("x", "PK\x03\x04rest") == "zip archive" && kindOf("x", "\xFD7zXZ\x00") == "xz archive");
    assert(kindOf("x", "\x28\xB5\x2F\xFD") == "zstd archive" && kindOf("x", "BZh9") == "bzip2 archive");
    assert(kindOf("x", "7z\xBC\xAF\x27\x1C") == "7z archive" && kindOf("a.tar", null) == "tar archive");
    assert(kindOf("x", "\xFF\xD8\xFF\xE0") == "JPEG image" && kindOf("x", "GIF89a") == "GIF image");
    assert(kindOf("x", "%PDF-1.7") == "PDF document" && kindOf("x", "SQLite format 3\0") == "SQLite database");
    assert(kindOf("state.JSON", "{\"a\": 1}") == "JSON text" && kindOf("C:\\dumps\\x.csv", null) == "CSV text");
    assert(kindOf("notes.txt", "hello") == "text" && kindOf("a.wav", null) == "WAV audio");
    assert(kindOf("data.bin", "\x01\x02\x00\x04") is null, "nothing known");
}

@("AttachmentKind: what the window tells of a file is told to the agents too")
unittest
{
    string kindOf(string name, const(char)[] head)
    {
        Attachment a;
        a.name = name;
        return AttachmentKind(a, cast(const(ubyte)[]) head).kind;
    }

    assert(kindOf("clip", "\x00\x00\x00\x20ftypisom") == "MP4 video" && kindOf("clip.mkv", "\x1A\x45\xDF\xA3") == "MKV video");
    assert(kindOf("shot", "RIFF\x10\x00\x00\x00WEBPVP8 ") == "WEBP image" && kindOf("sound", "fLaC\x00\x00") == "FLAC audio");
    assert(kindOf("no-extension", "plain text\n") == "text");
}

@("AttachmentKind: an archive always has its kind, the refusal to open it names it")
unittest
{
    foreach (name; ["a.rar", "a.lzma", "a.z", "a.lz", "a.tar.lzma", "a.7z", "a.tgz"])
    {
        Attachment a;
        a.name = name;
        const one = AttachmentKind(a, null);
        assert(one.archive && one.kind.length, name ~ ": " ~ one.kind);
    }
}
