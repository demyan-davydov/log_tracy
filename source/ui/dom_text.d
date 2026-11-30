//! A text of a log made safe for the DOM of Sciter (ptable_text/safetext): a NUL there faults it, a
//! control character becomes its picture, an invalid byte of UTF-8 is U+FFFD. For every text of a log
//! that goes to the DOM: the name and the date of a file sent in it, the text of the file. Sciter-free.
module ui.dom_text;

//! @brief `text` (a name, a date a writer sent, the text of a file) safe for the DOM of Sciter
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
    assert(safeForDom("a\x00b\x1Bc") == "a␀b␛c");
    assert(safeForDom("trigger.tar.lz4") == "trigger.tar.lz4");
    assert(safeForDom("") == "");
}

@("safeForDom: an invalid byte of UTF-8 is U+FFFD")
unittest
{
    assert(safeForDom("a\xFFb") == "a�b");
}
