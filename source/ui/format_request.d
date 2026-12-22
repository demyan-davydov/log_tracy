//! FormatRequest: what an open of a log asks of its format (the remembered one, detected again,
//! picked by the user, an exact choice), the choice it opens with, and whether a document open
//! already reads the log as asked (ui/app_session gives it a tab then, instead of a second one).
module ui.format_request;

import log_core.log_format : ChoiceOrigin, FormatChange, formatChangeOf, FormatChoice;

/// What an open asks of the format of the file: the one it had last time, detected again, the one
/// the user picked, or an exact choice (a finding's: the format with its variant and descriptions)
struct FormatRequest
{
    enum Kind : ubyte { remembered, detect, picked, exact }

    Kind kind;
    string id; /// of the format picked
    FormatChoice choice; /// the exact one

    static FormatRequest remembered() { return FormatRequest(Kind.remembered); }
    static FormatRequest exact(FormatChoice choice) { return FormatRequest(Kind.exact, "", choice); }
    /// The user picked `id`; an empty one asks to detect the format again
    static FormatRequest pick(string id) { return id.length ? FormatRequest(Kind.picked, id) : FormatRequest(Kind.detect); }

    /// The choice to open with: `saved` (the one the file is remembered with) for the remembered kind
    FormatChoice chosen(FormatChoice saved) const pure nothrow @nogc @safe
    {
        final switch (kind)
        {
            case Kind.remembered: return saved;
            case Kind.exact: return choice;
            case Kind.detect: return FormatChoice.init;
            case Kind.picked: return FormatChoice(id);
        }
    }

    /// Where the choice it opens with comes from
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

    /// Whether a document that reads the log in `has` reads it as asked (`detected`: its format
    /// was detected, not chosen; `outdone`: its lines told better columns than it has,
    /// Document.formatOutdone; `saved` as for chosen): the records and their decoding too, the
    /// descriptions of a choice are asked for as well. Detection, or nothing remembered, asks for a
    /// format detected, not one chosen before; one picked by hand is asked by its id alone (the variant and the
    /// encoding are the file's). One outdone is read as asked only by who asks for its very columns; a format
    /// remembered with none (Document.columnsTentative) is read by any others
    bool readBy(FormatChoice has, bool detected, bool outdone, FormatChoice saved) const pure nothrow @nogc @safe
    {
        final switch (kind)
        {
            case Kind.detect: return detected && !outdone;
            case Kind.picked: return has.id == id && !outdone;
            case Kind.remembered:
                // Nothing remembered, or a guess with its descriptions: detected (decoded by them)
                if (!saved.isSet)
                    return detected && !outdone && (!saved.descriptions.length || has.descriptions == saved.descriptions);
                if (!saved.lineTemplate.length)
                {
                    if (outdone)
                        return false;
                    has.lineTemplate = null;
                }
                return formatChangeOf(saved, has) == FormatChange.none;
            case Kind.exact: return formatChangeOf(choice, has) == FormatChange.none;
        }
    }
}

@("FormatRequest.origin: a format remembered has its variant told by the lines, an exact one is taken as it is")
unittest
{
    assert(FormatRequest.remembered.origin == ChoiceOrigin.remembered);
    assert(FormatRequest.exact(FormatChoice("logcat", 1)).origin == ChoiceOrigin.given);
    assert(FormatRequest.pick("logcat").origin == ChoiceOrigin.picked);
    assert(FormatRequest.pick("").origin == ChoiceOrigin.given, "no choice: detected");
}

@("FormatRequest.readBy: the records and the descriptions asked for, a format detected for detection, by the id alone if picked")
unittest
{
    const dlt = FormatChoice("dlt", 1);
    FormatChoice fibex = dlt;
    fibex.descriptions = "/fibex/a.xml";

    assert(FormatRequest.pick("").readBy(dlt, true, false, fibex), "detected: any detected");
    assert(!FormatRequest.pick("").readBy(dlt, false, false, FormatChoice.init), "one chosen before is not detected again");
    assert(FormatRequest.pick("dlt").readBy(FormatChoice("dlt", 2), false, false, fibex), "picked: its id");
    assert(!FormatRequest.pick("logcat").readBy(dlt, true, false, FormatChoice.init));

    assert(FormatRequest.remembered.readBy(dlt, true, false, FormatChoice.init), "nothing remembered: as detected");
    assert(!FormatRequest.remembered.readBy(dlt, false, false, FormatChoice.init), "nothing remembered: not one chosen");
    FormatChoice fibexOnly; // a guess remembered with its FIBEX: detected, decoded by it
    fibexOnly.descriptions = "/fibex/a.xml";
    assert(!FormatRequest.remembered.readBy(dlt, true, false, fibexOnly), "without the FIBEX remembered");
    assert(FormatRequest.remembered.readBy(fibex, true, false, fibexOnly));
    assert(FormatRequest.remembered.readBy(fibex, false, false, fibex));
    assert(!FormatRequest.remembered.readBy(dlt, true, false, fibex), "remembered with a FIBEX: decoded without it");
    assert(!FormatRequest.remembered.readBy(FormatChoice("dlt", 2), false, false, dlt), "other records");

    FormatChoice columns = FormatChoice("custom-text"), few = columns;
    columns.lineTemplate = "{level} {rest}";
    assert(FormatRequest.remembered.readBy(columns, false, false, few), "remembered with no columns yet: any");
    assert(!FormatRequest.remembered.readBy(few, false, false, columns));
    foreach (request; [FormatRequest.pick("custom-text"), FormatRequest.pick(""), FormatRequest.remembered])
        assert(!request.readBy(columns, true, true, FormatChoice.init), "its lines tell better columns");
    assert(!FormatRequest.remembered.readBy(few, false, true, few));
    assert(FormatRequest.remembered.readBy(columns, false, true, columns) && FormatRequest.exact(columns).readBy(columns, false, true, few),
        "its very columns asked");

    assert(FormatRequest.exact(fibex).readBy(fibex, false, false, FormatChoice.init));
    assert(!FormatRequest.exact(fibex).readBy(dlt, false, false, fibex), "the FIBEX of the finding");
}
