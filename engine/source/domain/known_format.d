//! KnownFormat: the format a log is shown in and how it was told (chosen, or detected by enough of the log or by too
//! few lines), and what follows for the next open of the log: what of the format to remember, and by what to read it anew.
module domain.known_format;

import log_core.log_format : ChoiceOrigin, FormatChoice;

//! How the format of a log was told, and whether more of the log may tell a better one
enum FormatTold : ubyte
{
    chosen, //!< by hand, remembered, or a finding's: only its variant is told by the first bytes
    //! chosen for a log with no byte, and nothing has confirmed it with its columns: the log is shown in it, custom text
    //! with no columns. While the first bytes are waited for they may confirm it, or tell other columns (the log is to be
    //! opened anew). If they have none the format can show, it stays so
    chosenByNothing,
    chosenByFewLines, //!< chosen, but its columns told by too few lines (custom text picked for a short log)
    byNothing, //!< detected before the bytes came (a log empty when opened): the first ones tell it
    byFewLines, //!< detected by too few lines (registry.linesToTell)
    settled, //!< detected, for good
}

//! The format of a log, as its document knows it at one moment (Document.knownFormat)
struct KnownFormat
{
    FormatChoice choice; //!< to open the log the same way again; unset for a document without one
    FormatTold told;
    //! More lines told a better format (BetterFormatFound) and the log is still shown in this one: who asks to detect
    //! the format, or for this one by its id, is to read the log anew, not to take this document
    bool outdone;

    //! Whether the format was detected, not chosen
    bool detected() const pure nothrow @nogc @safe
    {
        return told != FormatTold.chosen && told != FormatTold.chosenByNothing && told != FormatTold.chosenByFewLines;
    }

    //! Whether the format itself is a guess: not the one to remember for the log, more of it tells better
    bool guess() const pure nothrow @nogc @safe
    {
        return told == FormatTold.byNothing || told == FormatTold.byFewLines;
    }

    //! Whether the format was chosen and only its columns are a guess: it is to be remembered, its template of lines not.
    //! Not of chosenByNothing: no line has told any columns, there is no template to leave out
    bool columnsGuess() const pure nothrow @nogc @safe
    {
        return told == FormatTold.chosenByFewLines;
    }

    //! Whether the format and its columns are told for good: what is kept by them (a query pinned for the logs of the
    //! kind) is found again as the log is opened next
    bool forGood() const pure nothrow @nogc @safe
    {
        return (told == FormatTold.chosen || told == FormatTold.settled) && !outdone;
    }

    //! The choice without what is a guess: the format is to be detected then, its descriptions as they are; of one
    //! chosen its columns are to be told by the lines
    FormatChoice sure() const pure nothrow @nogc @safe
    {
        FormatChoice known = choice;
        if (guess)
            known = FormatChoice.toDetect(choice.descriptions);
        else if (columnsGuess)
            known.lineTemplate = null;
        return known;
    }

    //! The choice to read the log anew by once its lines told the format `better`: that, but of a format chosen without
    //! its columns, so that the new document tells them itself and knows whether its lines are enough
    FormatChoice choiceAnew(FormatChoice better) const pure nothrow @nogc @safe
    {
        if (!detected)
            better.lineTemplate = null;
        return better;
    }

    //! Where the choice of a document opened anew in place of this one comes from: one detected stays so
    ChoiceOrigin originAnew() const pure nothrow @nogc @safe
    {
        return detected ? ChoiceOrigin.detected : ChoiceOrigin.given;
    }
}

version (unittest)
{
    // A format with all a choice may have, told as `told`
    private KnownFormat custom(FormatTold told)
    {
        FormatChoice choice = FormatChoice("custom-text", 2);
        choice.descriptions = "/fibex/a.xml";
        choice.lineTemplate = "{level} {rest}";
        return KnownFormat(choice, told);
    }
}

@("KnownFormat.sure: all of a format told for good or chosen, only the descriptions of a guess, a format without the columns few lines told")
unittest
{
    foreach (told; [FormatTold.chosen, FormatTold.chosenByNothing, FormatTold.settled])
        assert(custom(told).sure == custom(told).choice);
    foreach (told; [FormatTold.byNothing, FormatTold.byFewLines])
        assert(!custom(told).sure.isSet && custom(told).sure.descriptions == "/fibex/a.xml" && !custom(told).sure.lineTemplate.length);
    FormatChoice noColumns = custom(FormatTold.chosen).choice;
    noColumns.lineTemplate = null;
    assert(custom(FormatTold.chosenByFewLines).sure == noColumns);
}

@("KnownFormat.forGood: not a guess, not one with a better told, not one its first bytes have not confirmed")
unittest
{
    foreach (told; [FormatTold.chosen, FormatTold.settled])
    {
        assert(custom(told).forGood);
        assert(!KnownFormat(custom(told).choice, told, outdone: true).forGood, "a better one was told");
    }
    foreach (told; [FormatTold.byNothing, FormatTold.byFewLines, FormatTold.chosenByNothing, FormatTold.chosenByFewLines])
        assert(!custom(told).forGood);
}

@("KnownFormat: a log read anew by a better format or the same one: detected stays detected, a chosen one tells its columns itself")
unittest
{
    FormatChoice better = FormatChoice("custom-text", 2);
    better.lineTemplate = "{level} {word}: {rest}";
    foreach (told; [FormatTold.byNothing, FormatTold.byFewLines, FormatTold.settled])
        assert(custom(told).originAnew == ChoiceOrigin.detected && custom(told).choiceAnew(better) == better);
    foreach (told; [FormatTold.chosen, FormatTold.chosenByNothing, FormatTold.chosenByFewLines])
        assert(custom(told).originAnew == ChoiceOrigin.given && custom(told).choiceAnew(better) == FormatChoice("custom-text", 2));
}
