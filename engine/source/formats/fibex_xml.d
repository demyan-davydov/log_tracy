//! What the readers of FIBEX share, knowing nothing of what they read in it (DLT messages,
//! SOME/IP services): the text of a file whatever its encoding, the entities of a text that must be FIBEX, the names of its elements
//! without their prefixes, their attributes and texts decoded, and how often a long read asks
//! whether to give up.
module formats.fibex_xml;

import std.encoding : EncodingScheme;
import utils.tr_text : trText, TrTextException;

//! @returns the text of the XML file of `bytes` in UTF-8: read as UTF-16 by its byte order mark or its first sign, as
//! the encoding of one byte its declaration names (ISO-8859-1 and -2, Windows-1250 to -1252), as UTF-8 else, whatever is declared
//! @throws UTFException if it is not UTF-8 then
string xmlText(const(ubyte)[] bytes)
{
    import log_core.text_encoding : TextEncoding, utf16ByBom, utf8Head;
    import std.exception : assumeUnique;
    import std.utf : validate;

    auto utf16 = utf16ByBom(bytes);
    if (utf16 == TextEncoding.utf8 && bytes.length >= 2 && (bytes[0] == 0) != (bytes[1] == 0))
        utf16 = bytes[1] == 0 ? TextEncoding.utf16le : TextEncoding.utf16be;
    if (utf16 != TextEncoding.utf8)
        return cast(string) utf8Head(bytes, utf16);
    if (auto scheme = declaredScheme(cast(const(char)[]) bytes))
        return textOfScheme(bytes, scheme);
    const text = cast(const(char)[]) bytes;
    validate(text);
    return (() @trusted => assumeUnique(text))();
}

// `bytes` of `scheme`, of one byte a sign, in UTF-8; a byte it has no sign for is U+FFFD
private string textOfScheme(const(ubyte)[] bytes, const EncodingScheme scheme)
{
    import std.encoding : INVALID_SEQUENCE;
    import std.exception : assumeUnique;
    import std.utf : encode;

    // Each of the 256 signs asked once: the scheme is a virtual call for every byte
    char[4][256] signs;
    size_t[256] lengths;
    foreach (i; 0 .. 256)
    {
        const ubyte[1] one = cast(ubyte) i;
        const(ubyte)[] left = one[];
        const c = scheme.safeDecode(left);
        lengths[i] = encode(signs[i], c == INVALID_SEQUENCE ? '\uFFFD' : c);
    }
    size_t length;
    foreach (b; bytes)
        length += lengths[b];
    auto text = new char[length];
    size_t at;
    foreach (b; bytes)
        foreach (c; signs[b][0 .. lengths[b]])
            text[at++] = c;
    return (() @trusted => assumeUnique(text))();
}

// The encoding of one byte a sign that the XML declaration at the start of `text` names; null for any other, for none
// named and for ASCII, which UTF-8 is too
private EncodingScheme declaredScheme(const(char)[] text)
{
    import std.algorithm : findSplitAfter, min;
    import std.encoding;
    import std.string : representation;

    enum start = "<?xml";
    if (text.length < start.length || text[0 .. start.length] != start)
        return null;
    // Looked for as bytes: what follows the declaration may be no UTF-8
    const end = countUntilByte(text[0 .. min(text.length, 256)].representation, '>');
    const value = text[0 .. end].findSplitAfter("encoding=")[1];
    if (value.length < 2)
        return null;
    const name = value[1 .. 1 + countUntilByte(value[1 .. $].representation, value[0])];
    EncodingScheme scheme;
    try
        scheme = EncodingScheme.create(name.idup);
    catch (EncodingException)
        return null;
    const oneByte = cast(EncodingSchemeLatin1) scheme || cast(EncodingSchemeLatin2) scheme || cast(EncodingSchemeWindows1250) scheme
        || cast(EncodingSchemeWindows1251) scheme || cast(EncodingSchemeWindows1252) scheme;
    return oneByte ? scheme : null;
}

private size_t countUntilByte(const(ubyte)[] bytes, char wanted) pure nothrow @nogc @safe
{
    foreach (i, b; bytes)
        if (b == wanted)
            return i;
    return bytes.length;
}

//! @brief The entities of the FIBEX `text` (simpleXML), a byte order mark skipped
//! @throws TrTextException if its root element is not FIBEX, Exception if it isn't XML
auto fibexEntities(string text)
{
    import dxml.parser : parseXML, simpleXML;

    if (text.length >= 3 && text[0 .. 3] == "\uFEFF")
        text = text[3 .. $];
    auto entities = parseXML!simpleXML(text); // throws XMLParsingException
    if (localName(entities.front.name) != "FIBEX")
        throw new TrTextException(trText("its root element is <{root}>, not <FIBEX>",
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
    assertThrown!TrTextException(fibexEntities(`<dltfilter/>`));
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
