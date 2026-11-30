//! The text of a file sent in a log as the File Info page shows it: its first bytes (the session reads
//! at most `textShown` of them) decoded (UTF-8, its BOM left out; UTF-16 by its BOM; an invalid byte as
//! U+FFFD; a character cut by the end left out) and made safe for the DOM of Sciter (ptable_text/
//! safetext: a NUL there faults it; a control character becomes its picture); and the other texts of the
//! log that go to the DOM, its name and its date (safeForDom). Sciter-free.
module ui.attachment_text;

//! The bytes of a file shown as text at most
enum size_t textShown = 256 * 1024;

//! @brief The text of the first bytes `head` of a file, safe for the DOM
//! @param cut - the file goes on after `head`: a character cut by its end is left out
string attachmentText(const(ubyte)[] head, bool cut)
{
    import log_core.text_encoding : bomLength, TextEncoding, utf16ByBom, utf8CutTail, utf8Head;
    import ptable.memory : Buffer, mallocAllocator;
    import ptable_text.safetext : safeText;
    import std.encoding : sanitize;
    import std.utf : toUTF16, toUTF8;

    const encoding = utf16ByBom(head);
    // UTF-16 by its BOM to UTF-8 (log_core/text_encoding: a lone surrogate is U+FFFD); the half of a
    // unit the end cut is not given to it
    if (encoding != TextEncoding.utf8 && cut && (head.length - bomLength(head, encoding)) % 2)
        head = head[0 .. $ - 1];
    auto bytes = cast(const(char)[]) utf8Head(head, encoding);
    bytes = bytes[bomLength(cast(const(ubyte)[]) bytes, TextEncoding.utf8) .. $];
    if (cut)
        bytes = bytes[0 .. $ - utf8CutTail(bytes)];
    const utf8 = sanitize(bytes.idup); // an invalid byte is U+FFFD
    auto scratch = Buffer!wchar(mallocAllocator());
    return toUTF8(safeText(toUTF16(utf8), scratch));
}

//! @brief A text of the log (a name, a date a writer sent) safe for the DOM of Sciter, by the rule of
//! the text of a file: a NUL faults Sciter, a control character becomes its picture; an invalid byte
//! of UTF-8 is U+FFFD
string safeForDom(string text)
{
    import ptable.memory : Buffer, mallocAllocator;
    import ptable_text.safetext : safeText;
    import std.encoding : sanitize;
    import std.utf : toUTF16, toUTF8;

    auto scratch = Buffer!wchar(mallocAllocator());
    return toUTF8(safeText(toUTF16(sanitize(text)), scratch));
}

@("safeForDom: a NUL and other controls are their pictures; a text of nothing unsafe is itself")
unittest
{
    assert(safeForDom("a\x00b\x1Bc") == "a\u2400b\u241Bc");
    assert(safeForDom("trigger.tar.lz4") == "trigger.tar.lz4");
    assert(safeForDom("") == "");
}

@("attachmentText: UTF-8 as it is, its BOM left out, line feeds and tabs kept")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "a\tb\nПривет 日本 🙂\r\n", false) == "a\tb\nПривет 日本 🙂\r\n");
    assert(attachmentText(cast(const(ubyte)[]) "\xEF\xBB\xBFwith a BOM", false) == "with a BOM");
}

@("attachmentText: UTF-16 by its BOM, either order")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "\xFF\xFEt\x00\xE9\x00", false) == "té");
    assert(attachmentText(cast(const(ubyte)[]) "\xFE\xFF\x00t\x00\xE9", false) == "té");
}

@("attachmentText: an invalid byte is U+FFFD; a character cut by the end of what is shown is left out")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "a\xFFb", false) == "a�b");
    assert(attachmentText(cast(const(ubyte)[]) "end \xD0", true) == "end ", "the file goes on: its rest is not shown");
    assert(attachmentText(cast(const(ubyte)[]) "end \xD0", false) == "end �", "the file ends there: it is broken");
}

@("attachmentText: a NUL and other controls are their pictures, safe for the DOM")
unittest
{
    assert(attachmentText(cast(const(ubyte)[]) "a\x00b\x07c\x7F", false) == "a␀b␇c␡");
    assert(attachmentText(cast(const(ubyte)[]) "a\rb", false) == "a␍b", "a CR within a line");
}
