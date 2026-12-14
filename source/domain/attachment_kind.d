//! What a file sent in a log is, by its first bytes and its name: AttachmentKind, the kind of file in
//! English for a model to read (utils/file_kind: "LZ4 archive"), whether it is an archive (utils/file_type; one
//! file compressed by gzip is none: utils/archive reads it as the log it holds)
//! and the id of the format that reads it as a log by its structure (formats/registry.detectStructuredFormat):
//! a hint, an opening detects the format of the whole head anew.
module domain.attachment_kind;

import domain.attachments : Attachment;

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
        import utils.file_kind : fileKind, fileKindHead;
        import utils.archive.archive : ArchiveKind, archiveKindOf;
        import utils.file_type : FileKind, fileTypeOf;

        kind = fileKind(head[0 .. (head.length < fileKindHead ? head.length : fileKindHead)], a.name);
        archive = fileTypeOf(head, a.name).kind == FileKind.archive && archiveKindOf(head) != ArchiveKind.gz;
        if (auto format = detectStructuredFormat(a.name, head))
            logFormat = format.info.id;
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
