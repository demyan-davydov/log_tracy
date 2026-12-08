//! Builders of SOME/IP for the unittests and the log generator (formats/generator): a message,
//! and FIBEX files of services (service interfaces with their methods, events and fields, data
//! types, codings, as the tools that write them lay them out). Not in the program: only in
//! unittests and with -d-version=LogGenerator.
module formats.someip.testing_utils;

version (unittest)
    version = SomeipBuilders;
else version (LogGenerator)
    version = SomeipBuilders;

version (SomeipBuilders):

import std.conv : to;

//! A SOME/IP message: its header, then `payload`; `length` of the header, -1: computed
ubyte[] someipMessage(ushort service, ushort method, ushort client, ushort session, ubyte type,
    ubyte returnCode, const(ubyte)[] payload, ubyte interfaceVersion = 1, ubyte protocol = 1, int length = -1)
{
    import formats.net.testing_utils : be16, be32;

    return be16(service) ~ be16(method) ~ be32(length >= 0 ? length : cast(uint)(8 + payload.length))
        ~ be16(client) ~ be16(session) ~ [protocol, interfaceVersion, type, returnCode] ~ payload;
}

//! The segment of SOME/IP-TP of `message` (its header and payload): `length` bytes of payload
//! from `at` at most
ubyte[] tpSegment(const(ubyte)[] message, size_t at, size_t length)
{
    import formats.net.testing_utils : be32;

    const payload = message[16 .. $];
    const more = at + length < payload.length;
    const piece = payload[at .. more ? at + length : $];
    return message[0 .. 4] ~ be32(cast(uint)(8 + 4 + piece.length)) ~ message[8 .. 14]
        ~ cast(const(ubyte)[])[cast(ubyte)(message[14] | 0x20), message[15]]
        ~ be32(cast(uint) at | (more ? 1 : 0)) ~ piece;
}

//! A FIBEX of `interfaces`, `datatypes` and `codings`
string someipFibex(string interfaces, string datatypes = "", string codings = "")
{
    return `<?xml version="1.0" encoding="UTF-8"?>
<fx:FIBEX xmlns:fx="http://www.asam.net/xml/fbx" xmlns:ho="http://www.asam.net/xml"
    xmlns:service="http://www.asam.net/xml/fbx/services" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <fx:ELEMENTS>
    <fx:SERVICE-INTERFACES>` ~ interfaces ~ `</fx:SERVICE-INTERFACES>
    <fx:DATATYPES>` ~ datatypes ~ `</fx:DATATYPES>
  </fx:ELEMENTS>
  <fx:PROCESSING-INFORMATION><fx:CODINGS>` ~ codings ~ `</fx:CODINGS></fx:PROCESSING-INFORMATION>
</fx:FIBEX>`;
}

//! A service interface: `content` its methods, events, fields
string serviceInterface(string name, uint id, uint major, string content)
{
    return `<fx:SERVICE-INTERFACE ID="/S/` ~ name ~ `"><ho:SHORT-NAME>` ~ name ~ `</ho:SHORT-NAME>
        <fx:SERVICE-IDENTIFIER>` ~ id.to!string ~ `</fx:SERVICE-IDENTIFIER>
        <service:API-VERSION><service:MAJOR>` ~ major.to!string ~ `</service:MAJOR>
        <service:MINOR>0</service:MINOR></service:API-VERSION>` ~ content ~ `
        <service:EVENT-GROUPS><service:EVENT-GROUP ID="/S/` ~ name ~ `/All"><ho:SHORT-NAME>All</ho:SHORT-NAME>
        <fx:SERVICE-IDENTIFIER>999</fx:SERVICE-IDENTIFIER></service:EVENT-GROUP></service:EVENT-GROUPS>
        </fx:SERVICE-INTERFACE>`;
}

//! Methods inside their element
string methods(const(string)[] items...)
{
    return `<service:METHODS>` ~ join(items) ~ `</service:METHODS>`;
}

//! Events inside their element
string events(const(string)[] items...)
{
    return `<service:EVENTS>` ~ join(items) ~ `</service:EVENTS>`;
}

//! Fields inside their element
string fields(const(string)[] items...)
{
    return `<service:FIELDS>` ~ join(items) ~ `</service:FIELDS>`;
}

//! A method: its input and return parameters
string method(string name, uint id, string inputs, string returns = "")
{
    return `<service:METHOD ID="/M/` ~ name ~ `"><ho:SHORT-NAME>` ~ name ~ `</ho:SHORT-NAME>
        <service:METHOD-IDENTIFIER>` ~ id.to!string ~ `</service:METHOD-IDENTIFIER>
        <service:INPUT-PARAMETERS>` ~ inputs ~ `</service:INPUT-PARAMETERS>
        <service:RETURN-PARAMETERS>` ~ returns ~ `</service:RETURN-PARAMETERS></service:METHOD>`;
}

//! An event: its parameters
string event(string name, uint id, string inputs)
{
    return `<service:EVENT ID="/E/` ~ name ~ `"><ho:SHORT-NAME>` ~ name ~ `</ho:SHORT-NAME>
        <service:METHOD-IDENTIFIER>` ~ id.to!string ~ `</service:METHOD-IDENTIFIER>
        <service:CALL-SEMANTIC>FIRE_AND_FORGET</service:CALL-SEMANTIC>
        <service:INPUT-PARAMETERS>` ~ inputs ~ `</service:INPUT-PARAMETERS></service:EVENT>`;
}

//! A field: its value, the IDs of its getter, setter and notifier (-1 for none)
string field(string name, string typeRef, int getter, int setter, int notifier, string extra = "")
{
    string accessors;
    if (getter >= 0)
        accessors ~= `<service:GETTER><service:METHOD-IDENTIFIER>` ~ getter.to!string
            ~ `</service:METHOD-IDENTIFIER></service:GETTER>`;
    if (setter >= 0)
        accessors ~= `<service:SETTER><service:METHOD-IDENTIFIER>` ~ setter.to!string
            ~ `</service:METHOD-IDENTIFIER></service:SETTER>`;
    if (notifier >= 0)
        accessors ~= `<service:NOTIFIER><service:NOTIFICATION-IDENTIFIER>` ~ notifier.to!string
            ~ `</service:NOTIFICATION-IDENTIFIER></service:NOTIFIER>`;
    return `<service:FIELD ID="/F/` ~ name ~ `"><ho:SHORT-NAME>` ~ name ~ `</ho:SHORT-NAME>
        <fx:DATATYPE-REF ID-REF="` ~ typeRef ~ `"/>` ~ extra ~ accessors ~ `</service:FIELD>`;
}

//! An input parameter; `extra` its array declaration, utilization...
string input(string name, string typeRef, uint position, string extra = "")
{
    return parameter("INPUT-PARAMETER", name, typeRef, position, extra);
}

//! A return parameter
string output(string name, string typeRef, uint position, string extra = "")
{
    return parameter("RETURN-PARAMETER", name, typeRef, position, extra);
}

//! A member of a structure or union
string member(string name, string typeRef, uint position, string extra = "")
{
    return `<fx:MEMBER ID="/Member/` ~ name ~ `"><ho:SHORT-NAME>` ~ name ~ `</ho:SHORT-NAME>
        <fx:DATATYPE-REF ID-REF="` ~ typeRef ~ `"/><fx:POSITION>` ~ position.to!string
        ~ `</fx:POSITION>` ~ extra ~ `</fx:MEMBER>`;
}

//! The utilization of a value: its byte order and the sizes of its fields (in bits, -1 none)
string utilization(bool bigEndian = true, int lengthField = -1, int arrayLengthField = -1,
    int typeField = -1, int bitLength = -1)
{
    string attributes;
    if (lengthField >= 0)
        attributes ~= `<fx:LENGTH-FIELD-SIZE>` ~ lengthField.to!string ~ `</fx:LENGTH-FIELD-SIZE>`;
    if (arrayLengthField >= 0)
        attributes ~= `<fx:ARRAY-LENGTH-FIELD-SIZE>` ~ arrayLengthField.to!string ~ `</fx:ARRAY-LENGTH-FIELD-SIZE>`;
    if (typeField >= 0)
        attributes ~= `<fx:TYPE-FIELD-SIZE>` ~ typeField.to!string ~ `</fx:TYPE-FIELD-SIZE>`;
    return `<fx:UTILIZATION>` ~ (bitLength >= 0 ? `<fx:BIT-LENGTH>` ~ bitLength.to!string ~ `</fx:BIT-LENGTH>` : "")
        ~ `<fx:IS-HIGH-LOW-BYTE-ORDER>` ~ (bigEndian ? "true" : "false") ~ `</fx:IS-HIGH-LOW-BYTE-ORDER>`
        ~ (attributes.length ? `<fx:SERIALIZATION-ATTRIBUTES>` ~ attributes ~ `</fx:SERIALIZATION-ATTRIBUTES>` : "")
        ~ `</fx:UTILIZATION>`;
}

//! The Data ID of a member or parameter (TLV)
string dataId(uint id)
{
    return `<fx:DATA-ID>` ~ id.to!string ~ `</fx:DATA-ID>`;
}

//! A member or parameter not mandatory: of a tagged structure, it may be left out (TLV)
enum notMandatory = `<fx:MANDATORY>false</fx:MANDATORY>`;

//! An array declaration of one dimension; -1 for no minimum or maximum
string array(int minimum, int maximum)
{
    return `<fx:ARRAY-DECLARATION>` ~ dimension(1, minimum, maximum) ~ `</fx:ARRAY-DECLARATION>`;
}

//! A dimension of an array declaration
string dimension(uint number, int minimum, int maximum)
{
    return `<fx:ARRAY-DIMENSION><fx:DIMENSION>` ~ number.to!string ~ `</fx:DIMENSION>`
        ~ (minimum >= 0 ? `<fx:MINIMUM-SIZE>` ~ minimum.to!string ~ `</fx:MINIMUM-SIZE>` : "")
        ~ (maximum >= 0 ? `<fx:MAXIMUM-SIZE>` ~ maximum.to!string ~ `</fx:MAXIMUM-SIZE>` : "")
        ~ `</fx:ARRAY-DIMENSION>`;
}

//! A common data type (UINT8, FLOAT32, ...); its coding by `codingRef` if not empty
string commonType(string id, string name, string codingRef = "")
{
    return `<fx:DATATYPE xsi:type="fx:COMMON-DATATYPE-TYPE" ID="` ~ id ~ `"><ho:SHORT-NAME>` ~ name
        ~ `</ho:SHORT-NAME>` ~ (codingRef.length ? `<fx:CODING-REF ID-REF="` ~ codingRef ~ `"/>` : "")
        ~ `</fx:DATATYPE>`;
}

//! The common data types of the usual names, IDs "/CommonDatatype_<name>"
string commonTypes(const(string)[] names...)
{
    string types;
    foreach (name; names)
        types ~= commonType("/CommonDatatype_" ~ name, name);
    return types;
}

//! A complex data type: `kind` STRUCTURE, UNION or TYPEDEF
string complexType(string id, string name, string kind, string members)
{
    return `<fx:DATATYPE xsi:type="fx:COMPLEX-DATATYPE-TYPE" ID="` ~ id ~ `"><ho:SHORT-NAME>` ~ name
        ~ `</ho:SHORT-NAME><fx:COMPLEX-DATATYPE-CLASS>` ~ kind ~ `</fx:COMPLEX-DATATYPE-CLASS>
        <fx:MEMBERS>` ~ members ~ `</fx:MEMBERS></fx:DATATYPE>`;
}

//! An enumeration: its coding, its elements as value and name in turn
string enumType(string id, string name, string codingRef, const(string)[] elements...)
{
    string items;
    for (size_t i = 0; i + 1 < elements.length; i += 2)
        items ~= `<fx:ENUM-ELEMENT><fx:VALUE>` ~ elements[i] ~ `</fx:VALUE><fx:SYNONYM>`
            ~ elements[i + 1] ~ `</fx:SYNONYM></fx:ENUM-ELEMENT>`;
    return `<fx:DATATYPE xsi:type="fx:ENUM-DATATYPE-TYPE" ID="` ~ id ~ `"><ho:SHORT-NAME>` ~ name
        ~ `</ho:SHORT-NAME><fx:CODING-REF ID-REF="` ~ codingRef ~ `"/><fx:ENUMERATION-ELEMENTS>`
        ~ items ~ `</fx:ENUMERATION-ELEMENTS></fx:DATATYPE>`;
}

//! A coding: its name, and its coded type if `baseType` isn't empty
string coding(string id, string name, string baseType = "", string attributes = "", string content = "")
{
    return `<fx:CODING ID="` ~ id ~ `"><ho:SHORT-NAME>` ~ name ~ `</ho:SHORT-NAME>`
        ~ (baseType.length ? `<ho:CODED-TYPE ho:BASE-DATA-TYPE="` ~ baseType ~ `" ` ~ attributes ~ `>`
            ~ content ~ `</ho:CODED-TYPE>` : "") ~ `</fx:CODING>`;
}

//! The coding of a string: `category` STANDARD-LENGTH-TYPE (fixed) or LEADING-LENGTH-INFO-TYPE
string stringCoding(string id, string encoding, string category, string byteOrderMark = "NONE",
    string termination = "NONE")
{
    return coding(id, id, "A_UNICODE2STRING", `CATEGORY="` ~ category ~ `" ENCODING="` ~ encoding
        ~ `" BYTE-ORDER-MARK="` ~ byteOrderMark ~ `" TERMINATION="` ~ termination ~ `"`);
}

private string parameter(string element, string name, string typeRef, uint position, string extra)
{
    return `<service:` ~ element ~ ` ID="/P/` ~ name ~ `"><ho:SHORT-NAME>` ~ name ~ `</ho:SHORT-NAME>
        <fx:DATATYPE-REF ID-REF="` ~ typeRef ~ `"/>` ~ extra ~ `<service:POSITION>` ~ position.to!string
        ~ `</service:POSITION></service:` ~ element ~ `>`;
}

private string join(const(string)[] items)
{
    string text;
    foreach (item; items)
        text ~= item;
    return text;
}
