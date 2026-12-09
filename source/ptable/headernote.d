//! The note of a table's header (`Table.setHeaderNote`): its text and its size as the painter measures it (`Painter.headerNoteSize`).
//! A new text is measured alone; the size is measured again with the columns, after a change of the look. Pure.
module ptable.headernote;

import ptable.column : Measured;
import ptable.painter : Painter;

struct HeaderNote
{
    private wstring _text;
    private Measured _size;

    /// The text, empty for none
    const(wchar)[] text() const { return _text; }

    /// Its size: the height is of its font, so a header has room for a note before there is one
    Measured size() const { return _size; }

    /// Whether there is a note to draw: a painter that measures no width for it draws none
    bool shown() const { return _text.length > 0 && _size.maxWidth > 0; }

    /// A new text, measured; false if it is the one there is
    bool set(const(wchar)[] text, Painter painter)
    {
        if (text == _text)
            return false;
        _text = text.idup;
        measure(painter);
        return true;
    }

    /// Measures it again (the look changed)
    void measure(Painter painter)
    {
        _size = painter.headerNoteSize(_text);
    }
}

@("HeaderNote: a new text is measured, the same one is not; shown only with a text and a width")
unittest
{
    final class Counting : Painter
    {
        int measured;
        override Measured headerNoteSize(const(wchar)[] note)
        {
            ++measured;
            return Measured(note.length * 10, note.length * 10, 16);
        }
    }

    auto painter = new Counting;
    HeaderNote note;
    assert(!note.shown);
    note.measure(painter);
    assert(note.size.height == 16 && !note.shown, "room for a note before there is one");
    assert(note.set("ab"w, painter) && note.size.maxWidth == 20 && note.shown && painter.measured == 2);
    assert(!note.set("ab"w, painter) && painter.measured == 2);
    assert(note.set(""w, painter) && !note.shown);
    assert(note.set("x"w, new Painter) && !note.shown, "a painter that measures no note: none to draw");
}
