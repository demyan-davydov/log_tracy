//! The text of a file sent in a log as the File Info page shows it: all its bytes decoded (UTF-8, its
//! BOM left out; UTF-16 by its BOM; an invalid byte as U+FFFD) and made safe for the DOM of Sciter
//! (ui/dom_text). Sciter-free.
module ui.attachment_text;

//! @brief The text of the bytes `bytes` of a file, safe for the DOM, in UTF-16 as Sciter takes it
wstring attachmentText(const(ubyte)[] bytes)
{
    import log_core.text_encoding : bomLength, TextEncoding, utf16ByBom, utf8Head;
    import ui.dom_text : safeForDomUtf16;

    // UTF-16 by its BOM to UTF-8 (log_core/text_encoding: a lone surrogate is U+FFFD)
    auto text = cast(const(char)[]) utf8Head(bytes, utf16ByBom(bytes));
    text = text[bomLength(cast(const(ubyte)[]) text, TextEncoding.utf8) .. $];
    return safeForDomUtf16(text.idup); // an invalid byte is U+FFFD
}

@("attachmentText: UTF-8 as it is, its BOM left out, line feeds and tabs kept")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "a\tb\nПривет 日本 🙂\r\n") == "a\tb\nПривет 日本 🙂\r\n"w);
    assert(attachmentText(cast(const(ubyte)[]) "\xEF\xBB\xBFwith a BOM") == "with a BOM"w);
}

@("attachmentText: UTF-16 by its BOM, either order")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "\xFF\xFEt\x00\xE9\x00") == "té"w);
    assert(attachmentText(cast(const(ubyte)[]) "\xFE\xFF\x00t\x00\xE9") == "té"w);
}

@("attachmentText: an invalid byte is U+FFFD, a broken character at the end too")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "a\xFFb") == "a�b"w);
    assert(attachmentText(cast(const(ubyte)[]) "end \xD0") == "end �"w);
}

@("attachmentText: a NUL and other controls are their pictures, safe for the DOM")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "a\x00b\x07c\x7F") == "a␀b␇c␡"w);
    assert(attachmentText(cast(const(ubyte)[]) "a\rb") == "a␍b"w, "a CR within a line");
}
