//! FormatRequest: what an open of a log asks of its format (the remembered one, detected again,
//! picked by the user, an exact choice), the choice it opens with, and whether a document open
//! already reads the log as asked: the one rule for the tabs of the window and the logs of the agents,
//! who take such a document instead of opening a second one.
module domain.format_request;

import domain.known_format : FormatTold, KnownFormat;
import log_core.log_format : ChoiceOrigin, FormatChange, formatChangeOf, FormatChoice;

//! What an open asks of the format of the file: the one it had last time, detected again, the one
//! the user picked, or an exact choice (a finding's: the format with its variant and descriptions)
struct FormatRequest
{
    enum Kind : ubyte { remembered, detect, picked, exact }

    Kind kind;
    string id; //!< of the format picked
    FormatChoice choice; //!< the exact one, or the one remembered (unset: none, or a guess kept by its descriptions only)
    string descriptions; //!< picked or detected: those the log is to be decoded by still, empty for none asked

    //! As the file was opened last time: `saved`, the choice it is remembered with, unset if none is
    static FormatRequest remembered(FormatChoice saved) { return FormatRequest(Kind.remembered, "", saved); }
    static FormatRequest exact(FormatChoice choice) { return FormatRequest(Kind.exact, "", choice); }
    //! The user picked `id`; an empty one asks to detect the format again. `had`: the choice the log was read by before,
    //! its descriptions (chosen by the user, no part of what the bytes tell) stay but in another format picked; none for
    //! who has none to keep (an agent)
    static FormatRequest pick(string id, FormatChoice had = FormatChoice.init)
    {
        auto request = FormatRequest(id.length ? Kind.picked : Kind.detect, id);
        if (!id.length || !had.isSet || had.id == id)
            request.descriptions = had.descriptions;
        return request;
    }

    //! The choice to open with; unset: the format is detected
    FormatChoice chosen() const pure nothrow @nogc @safe
    {
        final switch (kind)
        {
            case Kind.remembered, Kind.exact: return choice;
            case Kind.detect: return FormatChoice.toDetect(descriptions);
            case Kind.picked:
                auto asked = FormatChoice(id);
                asked.descriptions = descriptions;
                return asked;
        }
    }

    //! Where the choice it opens with comes from
    ChoiceOrigin origin() const pure nothrow @nogc @safe
    {
        final switch (kind)
        {
            case Kind.remembered: return ChoiceOrigin.remembered;
            case Kind.picked: return ChoiceOrigin.picked;
            case Kind.detect: // no choice
            case Kind.exact: return ChoiceOrigin.given;
        }
    }

    //! @brief Whether a document that reads the log in `has` reads it as asked, its records and their decoding:
    //! - detect: in a format detected, not chosen, with the descriptions to be kept;
    //! - picked: in the format of the id, whatever its variant and encoding (the file tells them), with the descriptions
    //!   to be kept;
    //! - remembered: in that very choice, but for a variant the lines tell (registry.inVariantOf), and its columns if it
    //!   is remembered with none (KnownFormat.columnsGuess); not in a guess, though the same by now: more lines may
    //!   change it. Nothing remembered: as detect;
    //! - exact: in that very choice.
    //! A document outdone (KnownFormat.outdone) reads it as asked only for who asks for its very columns
    bool readBy(KnownFormat has) const
    {
        import formats.registry : inVariantOf;

        final switch (kind)
        {
            case Kind.detect: return detectedIn(has, descriptions);
            case Kind.picked: return has.choice.id == id && !has.outdone && decodedBy(has, descriptions);
            case Kind.remembered:
                if (!choice.isSet)
                    return detectedIn(has, choice.descriptions);
                if (has.guess)
                    return false;
                if (!choice.lineTemplate.length)
                {
                    if (has.outdone)
                        return false;
                    has.choice.lineTemplate = null;
                }
                return formatChangeOf(inVariantOf(choice, has.choice), has.choice) == FormatChange.none;
            case Kind.exact: return formatChangeOf(choice, has.choice) == FormatChange.none;
        }
    }

    // Whether detection gives `has`, its records decoded by the descriptions asked for
    private static bool detectedIn(KnownFormat has, string descriptions)
    {
        return has.detected && !has.outdone && decodedBy(has, descriptions);
    }

    // Whether the records of `has` are decoded by the descriptions asked for: empty for any, and none are asked of a
    // format that takes none
    private static bool decodedBy(KnownFormat has, string descriptions)
    {
        import formats.registry : formatInfo;

        return !descriptions.length || has.choice.descriptions == descriptions
            || !formatInfo(has.choice.id).takesDescriptions;
    }
}

@("FormatRequest.origin: a format remembered has its variant told by the lines, an exact one is taken as it is")
unittest
{
    assert(FormatRequest.remembered(FormatChoice("logcat", 1)).origin == ChoiceOrigin.remembered);
    assert(FormatRequest.exact(FormatChoice("logcat", 1)).origin == ChoiceOrigin.given);
    assert(FormatRequest.pick("logcat").origin == ChoiceOrigin.picked);
    assert(FormatRequest.pick("").origin == ChoiceOrigin.given, "no choice: detected");
}

version (unittest)
{
    // The format of a document: detected for good, chosen, or one its lines told better than
    private KnownFormat settled(FormatChoice choice) { return KnownFormat(choice, FormatTold.settled); }
    private KnownFormat chosen(FormatChoice choice) { return KnownFormat(choice, FormatTold.chosen); }
    private KnownFormat outdone(FormatChoice choice) { return KnownFormat(choice, FormatTold.byFewLines, true); }
}

@("FormatRequest.readBy: the records and the descriptions asked for, a format detected for detection, by the id if picked")
unittest
{
    const dlt = FormatChoice("dlt", 1);
    FormatChoice fibex = dlt;
    fibex.descriptions = "/fibex/a.xml";

    assert(FormatRequest.pick("").readBy(settled(dlt)), "detected: any detected");
    assert(!FormatRequest.pick("").readBy(chosen(dlt)), "one chosen before is not detected again");
    assert(FormatRequest.pick("dlt").readBy(chosen(FormatChoice("dlt", 2))), "picked: its id");
    assert(!FormatRequest.pick("logcat").readBy(settled(dlt)));

    assert(FormatRequest.remembered(FormatChoice.init).readBy(settled(dlt)), "nothing remembered: as detected");
    assert(!FormatRequest.remembered(FormatChoice.init).readBy(chosen(dlt)), "nothing remembered: not one chosen");
    const fibexOnly = FormatChoice.toDetect("/fibex/a.xml"); // a guess remembered with its FIBEX: detected, decoded by it
    assert(!FormatRequest.remembered(fibexOnly).readBy(settled(dlt)), "without the FIBEX remembered");
    assert(FormatRequest.remembered(fibexOnly).readBy(settled(fibex)));
    assert(FormatRequest.remembered(fibex).readBy(chosen(fibex)));
    assert(!FormatRequest.remembered(fibex).readBy(settled(dlt)), "remembered with a FIBEX: decoded without it");
    assert(!FormatRequest.remembered(dlt).readBy(chosen(FormatChoice("dlt", 2))), "other records");

    FormatChoice columns = FormatChoice("custom-text"), few = columns;
    columns.lineTemplate = "{level} {rest}";
    assert(FormatRequest.remembered(few).readBy(chosen(columns)), "remembered with no columns yet: any");
    assert(!FormatRequest.remembered(columns).readBy(chosen(few)));
    foreach (request; [FormatRequest.pick("custom-text"), FormatRequest.pick(""), FormatRequest.remembered(FormatChoice.init)])
        assert(!request.readBy(outdone(columns)), "its lines tell better columns");
    assert(!FormatRequest.remembered(few).readBy(outdone(few)));
    assert(FormatRequest.remembered(columns).readBy(KnownFormat(columns, FormatTold.chosen, true)) && FormatRequest.exact(columns).readBy(outdone(columns)),
        "its very columns asked");

    const guess = KnownFormat(dlt, FormatTold.byFewLines);
    assert(!FormatRequest.remembered(dlt).readBy(guess), "more lines would change the format remembered");
    assert(FormatRequest.remembered(FormatChoice.init).readBy(guess) && FormatRequest.pick("").readBy(guess),
        "few lines still: what detection gives");
    assert(FormatRequest.exact(dlt).readBy(guess) && FormatRequest.pick("dlt").readBy(guess));

    assert(FormatRequest.exact(fibex).readBy(chosen(fibex)));
    assert(!FormatRequest.exact(fibex).readBy(chosen(dlt)), "the FIBEX of the finding");
}

@("FormatRequest.pick: the descriptions the log was decoded by stay, detected again or in the same format; a document decoded without them is not what is asked")
unittest
{
    FormatChoice had = FormatChoice("dlt", 1);
    had.descriptions = "/fibex/a.xml";
    const onlyFibex = FormatChoice.toDetect("/fibex/a.xml"); // of a guess: remembered without its format

    foreach (before; [had, onlyFibex])
        foreach (id; ["", "dlt"])
        {
            const request = FormatRequest.pick(id, before);
            const choice = request.chosen;
            assert(choice.id == id && choice.descriptions == "/fibex/a.xml" && choice.variant == 0, "the variant is the file's");
            assert(request.readBy(settled(had)));
            assert(!request.readBy(settled(FormatChoice("dlt", 1))), "decoded without them");
        }
    const other = FormatRequest.pick("logcat", had);
    assert(other.chosen == FormatChoice("logcat") && other.readBy(settled(FormatChoice("logcat", 1))),
        "of another format they are not");
    assert(FormatRequest.pick("").readBy(settled(had)), "none before: any");
}

@("FormatRequest.readBy: descriptions are not asked of a document whose format takes none")
unittest
{
    const text = settled(FormatChoice("text")), dlt = settled(FormatChoice("dlt", 1));
    FormatChoice had = FormatChoice("dlt", 1); // picked by mistake for a text
    had.descriptions = "/fibex/a.xml";

    assert(FormatRequest.pick("", had).readBy(text), "what detection gives: the text, with no FIBEX to decode it by");
    assert(FormatRequest.remembered(FormatChoice.toDetect("/fibex/a.xml")).readBy(text));
    assert(!FormatRequest.pick("", had).readBy(dlt), "a DLT is to be decoded by it");
}

@("FormatRequest.readBy: a format remembered is read in any variant its lines tell, in its own one of a binary format")
unittest
{
    assert(FormatRequest.remembered(FormatChoice("logcat", 1)).readBy(chosen(FormatChoice("logcat", 2))));
    assert(!FormatRequest.exact(FormatChoice("logcat", 1)).readBy(chosen(FormatChoice("logcat", 2))));
    assert(!FormatRequest.remembered(FormatChoice("dlt", 1)).readBy(chosen(FormatChoice("dlt", 2))));
}
