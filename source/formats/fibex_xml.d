//! What the readers of FIBEX share, knowing nothing of what they read in it (DLT messages,
//! SOME/IP services): the entities of a text that must be FIBEX, the names of its elements
//! without their prefixes, their attributes and texts decoded, and how often a long read asks
//! whether to give up.
module formats.fibex_xml;

import utils.ui_text : uiText, UiTextException;

//! @brief The entities of the FIBEX `text` (simpleXML), a byte order mark skipped
//! @throws UiTextException if its root element is not FIBEX, Exception if it isn't XML
auto fibexEntities(string text)
{
    import dxml.parser : parseXML, simpleXML;

    if (text.length >= 3 && text[0 .. 3] == "\uFEFF")
        text = text[3 .. $];
    auto entities = parseXML!simpleXML(text); // throws XMLParsingException
    if (localName(entities.front.name) != "FIBEX")
        throw new UiTextException(uiText("its root element is <{root}>, not <FIBEX>",
                "root", entities.front.name));
    return entities;
}

//! Asks `stop` once every `entities` entities read: a long file is given up without waiting
//! for its end
struct StopCheck
{
    //! How many XML entities are read between two questions to `stop`
    enum size_t entities = 4096;

    private bool delegate() nothrow _stop;
    private size_t _untilCheck = entities;

    this(bool delegate() nothrow stop) nothrow @nogc @safe
    {
        _stop = stop;
    }

    //! @returns true if `stop` was asked and gave the read up
    bool stopped() nothrow
    {
        if (_stop is null || --_untilCheck != 0)
            return false;
        _untilCheck = entities;
        return _stop();
    }
}

//! The name of an element without its namespace prefix
string localName(string name) pure nothrow @nogc @safe
{
    foreach_reverse (i, c; name)
        if (c == ':')
            return name[i + 1 .. $];
    return name;
}

//! The value of attribute `name` of the element `entity`, decoded; empty if it has none
string attribute(Entity)(Entity entity, string name)
{
    import dxml.util : decodeXML;

    foreach (a; entity.attributes)
        if (localName(a.name) == name)
            return decodeXML(a.value);
    return null;
}

//! The text of the element at the front of `entities`, decoded and stripped, the range left at
//! its end; the texts of the elements inside it are left out
string textOf(Entities)(ref Entities entities)
{
    import dxml.parser : EntityType;
    import dxml.util : decodeXML;
    import std.string : strip;

    string text;
    size_t depth = 0;
    for (entities.popFront(); !entities.empty; entities.popFront())
    {
        final switch (entities.front.type)
        {
        case EntityType.elementStart:
            depth++;
            break;
        case EntityType.elementEnd:
            if (depth == 0)
                return strip(text);
            depth--;
            break;
        case EntityType.text:
            if (depth == 0)
                text ~= decodeXML(entities.front.text);
            break;
        case EntityType.cdata:
            if (depth == 0)
                text ~= entities.front.text;
            break;
        case EntityType.comment, EntityType.pi, EntityType.elementEmpty:
            break;
        }
    }
    return strip(text);
}

//! `text` as a number, 0 if it isn't one
uint numberOf(string text) pure @safe
{
    import std.conv : ConvException, to;

    try
        return text.to!uint;
    catch (ConvException)
        return 0;
}

@("fibexEntities: a byte order mark skipped; XML that isn't FIBEX refused")
unittest
{
    import std.exception : assertThrown;

    assert(localName(fibexEntities("\uFEFF<fx:FIBEX xmlns:fx=\"f\"/>").front.name) == "FIBEX");
    assertThrown!UiTextException(fibexEntities(`<dltfilter/>`));
    assertThrown!Exception(fibexEntities(`not xml`));
}

@("StopCheck: asks once every so many entities, never with no delegate")
unittest
{
    size_t asked;
    auto check = StopCheck(() { ++asked; return asked > 1; });
    foreach (i; 0 .. StopCheck.entities - 1)
        assert(!check.stopped());
    assert(asked == 0);
    assert(!check.stopped() && asked == 1);
    foreach (i; 0 .. StopCheck.entities - 1)
        check.stopped();
    assert(check.stopped() && asked == 2);

    auto none = StopCheck(null);
    foreach (i; 0 .. StopCheck.entities * 2)
        assert(!none.stopped());
}
