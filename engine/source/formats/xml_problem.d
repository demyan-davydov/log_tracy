//! Why a file that is to be XML (a FIBEX, a .dlf) can't be read, in our own words: the XML library and Phobos tell it
//! in English only.
module formats.xml_problem;

import utils.tr_text : TrText, trText, trTextOf;

//! @returns the text for the user of `e`, thrown while the XML of a file was read: the place where it is no XML, or that
//! its text is no UTF-8; that of any other exception as it is (trTextOf)
TrText xmlProblem(const Exception e) @safe
{
    import dxml.parser : XMLParsingException;
    import std.utf : UTFException;

    if (const broken = cast(const XMLParsingException) e)
        return trText("broken XML at line {line}, column {column}", "line", broken.pos.line, "column", broken.pos.col);
    if (cast(const UTFException) e)
        return trText("its text is not UTF-8");
    return trTextOf(e);
}
