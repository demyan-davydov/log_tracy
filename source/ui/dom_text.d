//! A text of a log made safe for the DOM of Sciter (ptable_text/safetext): a NUL there faults it, a
//! control character becomes its picture, an invalid byte of UTF-8 is U+FFFD. For every text of a log
//! that goes to the DOM: the name and the date of a file sent in it, the text of the file. Sciter-free.
module ui.dom_text;

import ptable.memory : mallocAllocator;
import std.experimental.allocator : RCIAllocator;
import utils.ui_text : uiText, UiTextException;

//! @brief `text` (a name, a date a writer sent, the text of a file) safe for the DOM of Sciter
string safeForDom(string text)
{
    import std.utf : toUTF8;

    return toUTF8(safeForDomUtf16(text));
}

//! @brief `text` safe for the DOM of Sciter, in UTF-16 as Sciter takes it: a big text (the text of a
//! file) made so off the UI thread, which then only hands it on. Throws UiTextException: no memory for
//! the copy of a text with something unsafe in it
//! @param scratchMemory - where that copy is made
wstring safeForDomUtf16(string text, RCIAllocator scratchMemory = mallocAllocator())
{
    import ptable.memory : Buffer;
    import ptable_text.safetext : safeText;
    import std.encoding : sanitize;
    import std.utf : toUTF16;

    auto scratch = Buffer!wchar(scratchMemory);
    const wide = toUTF16(sanitize(text));
    const safe = safeText(wide, scratch);
    if (safe.length != wide.length) // no memory for the copy: never shown as a text of nothing
        throw new UiTextException(uiText("not enough memory for the text"));
    return safe is wide ? wide : safe.idup; // nothing unsafe: no copy; else out of the scratch, which goes
}

@("safeForDom: a NUL and other controls are their pictures; a text of nothing unsafe is itself")
unittest
{
    assert(safeForDom("a\x00b\x1Bc") == "a␀b␛c");
    assert(safeForDom("trigger.tar.lz4") == "trigger.tar.lz4");
    assert(safeForDom("") == "");
}

@("safeForDomUtf16: the same text as safeForDom, in UTF-16; a text of nothing unsafe is not copied again")
unittest
{
    assert(safeForDomUtf16("a\x00b\x1Bc Привет 🙂") == "a␀b␛c Привет 🙂"w);
    assert(safeForDomUtf16("a\xFFb") == "a�b"w);
    assert(safeForDomUtf16("plain") == "plain"w);
    assert(safeForDomUtf16("") == ""w);
}

@("safeForDomUtf16: no memory for the copy is a failure, never a text of nothing")
unittest
{
    import std.exception : assertThrown;
    import std.experimental.allocator : allocatorObject;
    import std.experimental.allocator.building_blocks.null_allocator : NullAllocator;
    import utils.ui_text : UiTextException;

    auto noMemory = allocatorObject(NullAllocator.instance); // gives no memory
    assertThrown!UiTextException(safeForDomUtf16("a\x00b", noMemory), "a copy needed, none made");
    assert(safeForDomUtf16("plain", noMemory) == "plain"w, "nothing unsafe: no copy, no memory needed");
    assert(safeForDomUtf16("", noMemory) == ""w);
}

@("safeForDom: an invalid byte of UTF-8 is U+FFFD")
unittest
{
    assert(safeForDom("a\xFFb") == "a�b");
}
