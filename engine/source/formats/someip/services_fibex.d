//! Reads the SOME/IP services of FIBEX files (formats/someip/services): each SERVICE-INTERFACE
//! with its ID and major version, its METHODS and EVENTS with their parameters by POSITION, its
//! FIELDS as the methods of their GETTER, SETTER and NOTIFIER; the DATATYPES (common, enum,
//! structure, union, typedef) and the CODINGS of PROCESSING-INFORMATION they refer to. Types
//! are referred to across the files of a folder: references are resolved once all are read.
//! What is read goes into drafts, made into the model once all files are read
//! (formats/someip/services_drafts).
module formats.someip.services_fibex;

import formats.fibex_xml : attribute, fibexEntities, localName, numberOf, StopCheck, textOf;
import formats.someip.services;
import formats.someip.services_drafts;
import std.algorithm : max;

//! Reads the services of FIBEX files one after another: a type is found by its ID in any of them
final class SomeipServicesReader
{
    private FileDrafts _all; // of the files read

    //! @brief Adds the services, types and codings of the FIBEX `text`
    //! @param stop - asked while it is read: true gives the read up
    //! @returns false if `stop` gave it up
    //! @throws Exception if it isn't FIBEX: nothing of it is added then
    bool read(string text, scope bool delegate() nothrow stop = null)
    {
        import dxml.parser : EntityType;

        auto entities = fibexEntities(text);
        auto check = StopCheck(stop);
        Draft d;
        for (; !entities.empty; entities.popFront())
        {
            if (check.stopped())
                return false;
            const type = entities.front.type;
            if (type == EntityType.elementEnd)
                close(d, localName(entities.front.name));
            else if (type == EntityType.elementStart)
                open(d, entities);
        }
        _all.add(d.file);
        return true;
    }

    //! The services read, the reader emptied
    immutable(SomeipServices) finish()
    {
        scope (exit)
            _all = FileDrafts.init;
        return buildServices(_all.services, _all.types, _all.typeIds, _all.codings);
    }

    // An element started: a draft opened, or a text or an attribute of the one open taken
    private void open(Entities)(ref Draft d, ref Entities entities)
    {
        const name = localName(entities.front.name);
        if (d.inEventGroup)
            return;
        ValueDraft* holder = d.inValue ? &d.value : d.inField ? &d.field.value : null;
        switch (name)
        {
        case "SERVICE-INTERFACE":
            d.service = ServiceDraft.init;
            d.inService = true;
            break;
        case "EVENT-GROUP":
            d.inEventGroup = d.inService;
            break;
        case "METHOD", "EVENT":
            if (d.inService)
            {
                d.method = MethodDraft.init;
                d.inMethod = true;
            }
            break;
        case "FIELD":
            if (d.inService)
            {
                d.field = FieldDraft.init;
                d.inField = true;
            }
            break;
        case "GETTER", "SETTER", "NOTIFIER":
            if (d.inField)
                d.accessor = name == "GETTER" ? &d.field.getter : name == "SETTER" ? &d.field.setter : &d.field.notifier;
            break;
        case "INPUT-PARAMETER", "RETURN-PARAMETER":
            if (d.inMethod)
            {
                d.value = ValueDraft.init;
                d.inValue = true;
                d.output = name == "RETURN-PARAMETER";
            }
            break;
        case "MEMBER":
            if (d.inType)
            {
                d.value = ValueDraft.init;
                d.inValue = true;
            }
            break;
        case "ARRAY-DIMENSION":
            if (holder !is null)
            {
                d.dimension = DimensionDraft.init;
                d.inDimension = true;
            }
            break;
        case "DATATYPE":
            if (!d.inService)
            {
                d.type = TypeDraft.init;
                d.typeId = attribute(entities.front, "ID");
                d.type.kind = localName(attribute(entities.front, "type"));
                d.inType = true;
            }
            break;
        case "ENUM-ELEMENT":
            if (d.inType)
            {
                d.element = SomeipEnumElement.init;
                d.inElement = true;
            }
            break;
        case "CODING":
            d.coding = CodingDraft.init;
            d.codingId = attribute(entities.front, "ID");
            d.inCoding = true;
            break;
        case "CODED-TYPE":
            if (d.inCoding)
            {
                d.coding.baseType = attribute(entities.front, "BASE-DATA-TYPE");
                d.coding.category = attribute(entities.front, "CATEGORY");
                d.coding.encoding = attribute(entities.front, "ENCODING");
                d.coding.byteOrderMark = attribute(entities.front, "BYTE-ORDER-MARK");
                d.coding.termination = attribute(entities.front, "TERMINATION");
            }
            break;
        case "SHORT-NAME":
            if (d.inValue)
                d.value.name = textOf(entities);
            else if (d.inMethod)
                d.method.name = textOf(entities);
            else if (d.inField)
                d.field.value.name = textOf(entities);
            else if (d.inService)
                d.service.name = textOf(entities);
            else if (d.inType)
                d.type.name = textOf(entities);
            else if (d.inCoding)
                d.coding.name = textOf(entities);
            break;
        case "SERVICE-IDENTIFIER":
            if (d.inService && !d.inMethod && !d.inField)
            {
                d.service.id = numberOf(textOf(entities));
                d.service.hasId = true;
            }
            break;
        case "MAJOR":
            if (d.inService)
                d.service.major = numberOf(textOf(entities));
            break;
        case "METHOD-IDENTIFIER", "NOTIFICATION-IDENTIFIER":
            if (d.accessor !is null)
                *d.accessor = numberOf(textOf(entities));
            else if (d.inMethod)
            {
                d.method.id = numberOf(textOf(entities));
                d.method.hasId = true;
            }
            break;
        case "DATATYPE-REF":
            if (holder !is null)
                holder.typeRef = attribute(entities.front, "ID-REF");
            break;
        case "POSITION":
            if (d.inValue)
                d.value.position = numberOf(textOf(entities));
            break;
        case "IS-HIGH-LOW-BYTE-ORDER":
            if (holder !is null)
                holder.bigEndian = isFalse(textOf(entities)) ? 0 : 1;
            break;
        case "LENGTH-FIELD-SIZE":
            if (holder !is null)
                holder.lengthField = numberOf(textOf(entities));
            break;
        case "ARRAY-LENGTH-FIELD-SIZE":
            if (holder !is null)
                holder.arrayLengthField = numberOf(textOf(entities));
            break;
        case "BIT-ALIGNMENT":
            // Of the value, or of a dimension of it: either way what follows may be padded
            if (holder !is null)
                holder.bitAlignment = max(holder.bitAlignment, numberOf(textOf(entities)));
            break;
        case "TYPE-FIELD-SIZE":
            if (holder !is null)
                holder.typeField = numberOf(textOf(entities));
            break;
        case "BIT-LENGTH":
            if (d.inCoding)
                d.coding.bitLength = numberOf(textOf(entities));
            else if (holder !is null)
                holder.bitLength = numberOf(textOf(entities));
            break;
        case "DATA-ID":
            if (holder !is null)
                holder.dataId = dataIdOf(textOf(entities));
            break;
        case "MANDATORY":
            // Of a parameter or a member: a field's accessors may have one of their own
            if (d.inValue && isFalse(textOf(entities)))
                d.value.optional = true;
            break;
        case "DIMENSION":
            if (d.inDimension)
                d.dimension.number = numberOf(textOf(entities));
            break;
        case "MINIMUM-SIZE":
            if (d.inDimension)
            {
                d.dimension.minimum = numberOf(textOf(entities));
                d.dimension.hasMinimum = true;
            }
            break;
        case "MAXIMUM-SIZE":
            if (d.inDimension)
            {
                d.dimension.maximum = numberOf(textOf(entities));
                d.dimension.hasMaximum = true;
            }
            break;
        case "CODING-REF":
            if (d.inType)
                d.type.codingRef = attribute(entities.front, "ID-REF");
            break;
        case "COMPLEX-DATATYPE-CLASS":
            if (d.inType)
                d.type.complexClass = textOf(entities);
            break;
        case "VALUE":
            if (d.inElement)
                d.element.value = enumValueOf(textOf(entities));
            break;
        case "SYNONYM":
            if (d.inElement)
                d.element.name = textOf(entities);
            break;
        default:
            break;
        }
    }

    // An element ended: the draft it opened added to the one it is in
    private void close(ref Draft d, string name)
    {
        if (d.inEventGroup)
        {
            if (name == "EVENT-GROUP")
                d.inEventGroup = false;
            return;
        }
        switch (name)
        {
        case "SERVICE-INTERFACE":
            if (d.inService)
                d.file.services ~= d.service;
            d.inService = false;
            break;
        case "METHOD", "EVENT":
            if (d.inMethod)
                d.service.methods ~= d.method;
            d.inMethod = false;
            break;
        case "FIELD":
            if (d.inField)
                d.service.fields ~= d.field;
            d.inField = false;
            break;
        case "GETTER", "SETTER", "NOTIFIER":
            d.accessor = null;
            break;
        case "INPUT-PARAMETER", "RETURN-PARAMETER":
            if (d.inValue && d.inMethod)
            {
                if (d.output)
                    d.method.output ~= d.value;
                else
                    d.method.input ~= d.value;
            }
            d.inValue = false;
            break;
        case "MEMBER":
            if (d.inValue && d.inType)
                d.type.members ~= d.value;
            d.inValue = false;
            break;
        case "ARRAY-DIMENSION":
            if (d.inDimension)
            {
                if (d.inValue)
                    d.value.dimensions ~= d.dimension;
                else if (d.inField)
                    d.field.value.dimensions ~= d.dimension;
            }
            d.inDimension = false;
            break;
        case "DATATYPE":
            if (d.inType && d.typeId.length)
                d.file.addType(d.typeId, d.type);
            d.inType = false;
            break;
        case "ENUM-ELEMENT":
            if (d.inElement)
                d.type.elements ~= d.element;
            d.inElement = false;
            break;
        case "CODING":
            if (d.inCoding && d.codingId.length)
                d.file.codings.require(d.codingId, d.coding);
            d.inCoding = false;
            break;
        default:
            break;
        }
    }

}

private:

// The drafts of a file, or of several: of two types or codings of one ID the first
struct FileDrafts
{
    ServiceDraft[] services;
    TypeDraft[string] types;
    string[] typeIds; // in the order read: the indices of the types
    CodingDraft[string] codings;

    void addType(string id, ref TypeDraft type)
    {
        if (id in types)
            return;
        types[id] = type;
        typeIds ~= id;
    }

    void add(ref FileDrafts next)
    {
        services ~= next.services;
        foreach (id; next.typeIds)
            addType(id, next.types[id]);
        foreach (id, ref coding; next.codings)
            codings.require(id, coding);
    }
}

// What is being read: each element opens at most one draft of its kind
struct Draft
{
    FileDrafts file; // what was read whole
    ServiceDraft service;
    MethodDraft method;
    FieldDraft field;
    ValueDraft value;
    DimensionDraft dimension;
    TypeDraft type;
    string typeId;
    SomeipEnumElement element;
    CodingDraft coding;
    string codingId;
    int* accessor; // the ID of the getter, setter or notifier being read
    bool inService, inMethod, inField, inValue, inDimension, inType, inElement, inCoding, inEventGroup;
    bool output; // the value is a return parameter
}

// The Data ID of `text`, past those of 12 bits (unsupported) if it isn't a number
long dataIdOf(string text) pure @safe
{
    import std.conv : ConvException, to;

    try
        return text.to!uint;
    catch (ConvException)
        return uint.max;
}

// Whether the xs:boolean `text` is false: "false" or "0"
bool isFalse(string text) pure nothrow @safe
{
    return text == "false" || text == "0";
}

// The value of an enumeration element, a negative one in two's complement
ulong enumValueOf(string text) @safe
{
    import std.conv : ConvException, to;

    try
        return text.length && text[0] == '-' ? cast(ulong) text.to!long : text.to!ulong;
    catch (ConvException)
        return 0;
}

// ─── Tests ────────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.someip.testing_utils;

    immutable(SomeipServices) parse(const(string)[] texts...)
    {
        auto reader = new SomeipServicesReader;
        foreach (text; texts)
            reader.read(text);
        return reader.finish();
    }

    const(SomeipType)* typeAt(const SomeipServices services, ref const SomeipValue v)
    {
        return v.type < services.types.length ? &services.types[v.type] : null;
    }
}

@("SomeipServicesReader: a service, its event and its parameter of a common type")
unittest
{
    const services = parse(someipFibex(serviceInterface("TestService", 123, 1,
            events(event("TimeEvent", 32_773, input("Timestamp", "/CommonDatatype_INT64", 0, utilization())))),
            commonTypes("INT64")));
    assert(services.length == 1);
    const m = services.find(123, 1, 32_773);
    assert(m !is null && m.serviceName == "TestService" && m.name == "TimeEvent");
    assert(m.input.length == 1 && m.output.length == 0);
    assert(m.input[0].name == "Timestamp" && m.input[0].order == SomeipOrder.big);
    const t = typeAt(services, m.input[0]);
    assert(t !is null && t.kind == SomeipTypeKind.signed && t.size == 8);
}

@("SomeipServicesReader: the parameters of a method by their position, the return ones apart")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 2, methods(method("echo", 7,
            input("B", "/CommonDatatype_UINT16", 1) ~ input("A", "/CommonDatatype_BOOL", 0),
            output("R", "/CommonDatatype_FLOAT32", 0, utilization(false))))),
            commonTypes("UINT16", "BOOL", "FLOAT32")));
    const m = services.find(1, 2, 7);
    assert(m.name == "echo");
    assert(m.input.length == 2 && m.input[0].name == "A" && m.input[1].name == "B");
    assert(m.input[0].order == SomeipOrder.inherited, "no utilization: of the value it is in");
    assert(typeAt(services, m.input[0]).kind == SomeipTypeKind.boolean);
    assert(m.output.length == 1 && m.output[0].order == SomeipOrder.little);
    assert(typeAt(services, m.output[0]).kind == SomeipTypeKind.floating);
}

@("SomeipServicesReader: a field is its getter, setter and notifier")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1,
            fields(field("Volume", "/CommonDatatype_UINT8", 10, 11, 32_770),
            field("Name", "/CommonDatatype_UINT8", 30, -1, -1))), commonTypes("UINT8")));
    assert(services.length == 4);
    const getter = services.find(1, 1, 10);
    assert(getter.name == "Volume.get" && !getter.input.length && getter.output[0].name == "Volume");
    const setter = services.find(1, 1, 11);
    assert(setter.name == "Volume.set" && setter.input.length == 1 && setter.output.length == 1);
    const notifier = services.find(1, 1, 32_770);
    assert(notifier.name == "Volume" && notifier.input.length == 1 && !notifier.output.length);
    assert(services.find(1, 1, 30).name == "Name.get");
}

@("SomeipServicesReader: the service ID of an event group is not the service's")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 5, 1,
            methods(method("m", 1, ""))), ""));
    assert(services.find(5, 1, 1) !is null);
    assert(services.find(999, 1, 1) is null);
}

@("SomeipServicesReader: structures, unions and typedefs, their members by position")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("s", "/T/Struct", 0) ~ input("u", "/T/Union", 1, utilization(typeField: 8))
            ~ input("t", "/T/Alias", 2)))),
            commonTypes("UINT8", "UINT32")
            ~ complexType("/T/Struct", "Struct", "STRUCTURE",
                member("b", "/CommonDatatype_UINT32", 1) ~ member("a", "/CommonDatatype_UINT8", 0))
            ~ complexType("/T/Union", "Union", "UNION", member("x", "/CommonDatatype_UINT8", 0))
            ~ complexType("/T/Alias", "Alias", "TYPEDEF", member("v", "/CommonDatatype_UINT32", 0))));
    const m = services.find(1, 1, 1);
    const s = typeAt(services, m.input[0]);
    assert(s.kind == SomeipTypeKind.structure && s.name == "Struct");
    assert(s.members.length == 2 && s.members[0].name == "a" && s.members[1].name == "b");
    assert(m.input[0].lengthField == 0, "a structure has no length field unless told");
    assert(typeAt(services, m.input[1]).kind == SomeipTypeKind.union_);
    assert(m.input[1].lengthField == 4 && m.input[1].typeField == 1, "the type field told, the length by default");
    assert(typeAt(services, m.input[2]).kind == SomeipTypeKind.typedef_);
}

@("SomeipServicesReader: an enumeration of its coding, its elements")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("e", "/T/Enum", 0)))),
            enumType("/T/Enum", "Mode", "/Coding_UINT16", "1", "ON", "2", "OFF"),
            coding("/Coding_UINT16", "UINT16")));
    const t = typeAt(services, services.find(1, 1, 1).input[0]);
    assert(t.kind == SomeipTypeKind.enumeration && t.size == 2);
    assert(t.elements == [SomeipEnumElement(1, "ON"), SomeipEnumElement(2, "OFF")]);
}

@("SomeipServicesReader: arrays fixed and dynamic, their length fields, outermost first")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("fixed", "/CommonDatatype_UINT8", 0, array(3, 3))
            ~ input("dynamic", "/CommonDatatype_UINT8", 1, array(1, 10) ~ utilization(arrayLengthField: 16))
            ~ input("unbounded", "/CommonDatatype_UINT8", 2, array(-1, -1))
            ~ input("matrix", "/CommonDatatype_UINT8", 3, `<fx:ARRAY-DECLARATION>` ~ dimension(2, 2, 2)
                ~ dimension(1, -1, 5) ~ `</fx:ARRAY-DECLARATION>`)))),
            commonTypes("UINT8")));
    const m = services.find(1, 1, 1);
    assert(m.input[0].dimensions == [SomeipDimension(3, 0, true)]);
    assert(m.input[1].dimensions == [SomeipDimension(0, 2)]);
    assert(m.input[2].dimensions == [SomeipDimension(0, 4)], "a length field of 32 bits by default");
    assert(m.input[3].dimensions == [SomeipDimension(0, 4), SomeipDimension(2, 0, true)]);
}

@("SomeipServicesReader: strings by their coding: encoding, fixed or of a length field, BOM, termination")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("fixed", "/T/Fixed", 0, utilization(bitLength: 88))
            ~ input("dynamic", "/T/Dynamic", 1, utilization(lengthField: 16))
            ~ input("named", "/T/Named", 2)))),
            commonType("/T/Fixed", "STRINGUTF8FIXED", "/Coding_Fixed")
            ~ commonType("/T/Dynamic", "STRINGUTF16DYNAMIC", "/Coding_Dynamic")
            ~ commonType("/T/Named", "STRING_UTF16_DYNAMIC"),
            stringCoding("/Coding_Fixed", "UTF-8", "STANDARD-LENGTH-TYPE")
            ~ stringCoding("/Coding_Dynamic", "UTF-16", "LEADING-LENGTH-INFO-TYPE", "EXPLICIT", "ZERO")));
    const m = services.find(1, 1, 1);
    const fixed = typeAt(services, m.input[0]);
    assert(fixed.kind == SomeipTypeKind.text && fixed.encoding == SomeipEncoding.utf8 && fixed.fixedLength);
    assert(m.input[0].length == 11);
    const dynamic = typeAt(services, m.input[1]);
    assert(dynamic.kind == SomeipTypeKind.text && dynamic.encoding == SomeipEncoding.utf16);
    assert(!dynamic.fixedLength && dynamic.byteOrderMark && dynamic.terminated);
    assert(m.input[1].lengthField == 2);
    const named = typeAt(services, m.input[2]);
    assert(named.kind == SomeipTypeKind.text && named.encoding == SomeipEncoding.utf16 && !named.fixedLength);
    assert(m.input[2].lengthField == 4, "a length field of 32 bits by default");
}

@("SomeipServicesReader: bit fields as their whole type, members of Data IDs tagged; more bits, a missing type, an odd field not decoded")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("bits", "/CommonDatatype_UINT8", 0, utilization(bitLength: 4))
            ~ input("coded", "/T/Bits12", 1) ~ input("optional", "/T/Optional", 2)
            ~ input("missing", "/T/None", 3) ~ input("odd", "/T/Struct", 4, utilization(lengthField: 12))))),
            commonTypes("UINT8") ~ commonType("/T/Bits12", "Bits12", "/Coding_Bits12")
            ~ complexType("/T/Optional", "Optional", "STRUCTURE",
                member("a", "/CommonDatatype_UINT8", 0, `<fx:DATA-ID>1</fx:DATA-ID><fx:MANDATORY>false</fx:MANDATORY>`))
            ~ complexType("/T/Struct", "Struct", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0)),
            coding("/Coding_Bits12", "Bits12", "A_UINT16", "", `<ho:BIT-LENGTH>12</ho:BIT-LENGTH>`)));
    const m = services.find(1, 1, 1);
    assert(m.input[0].type != SomeipValue.noType, "4 bits of a byte: the byte (SOME/IP)");
    assert(typeAt(services, m.input[1]).kind == SomeipTypeKind.unsigned, "12 bits of a UINT16: the UINT16");
    const optional = typeAt(services, m.input[2]);
    assert(optional.kind == SomeipTypeKind.structure && optional.tagged, "tag, length, value");
    assert(optional.members[0].dataId == 1);
    assert(m.input[2].lengthField == 4, "a tagged structure has a length field, 32 bits unless told");
    assert(m.input[3].type == SomeipValue.noType);
    assert(m.input[4].type == SomeipValue.noType, "a length field of 12 bits");
}

@("SomeipServicesReader: a type of another file of the folder is found; the first of an ID kept")
unittest
{
    const service = someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1, input("v", "/T/Shared", 0)))));
    const types = someipFibex("", commonType("/T/Shared", "UINT16"));
    const again = someipFibex("", commonType("/T/Shared", "UINT8"));
    const services = parse(service, types, again);
    const t = typeAt(services, services.find(1, 1, 1).input[0]);
    assert(t !is null && t.kind == SomeipTypeKind.unsigned && t.size == 2);
}

@("SomeipServicesReader: a FIBEX of DLT messages has no services; stopped, it gives up")
unittest
{
    import std.array : replicate;

    assert(parse(`<fx:FIBEX xmlns:fx="f" xmlns:ho="h"><fx:ELEMENTS><fx:PDUS><fx:PDU ID="P_T">
        <ho:SHORT-NAME>P_T</ho:SHORT-NAME><fx:BYTE-LENGTH>0</fx:BYTE-LENGTH></fx:PDU></fx:PDUS>
        <fx:FRAMES><fx:FRAME ID="ID_1"><ho:SHORT-NAME>ID_1</ho:SHORT-NAME></fx:FRAME></fx:FRAMES>
        </fx:ELEMENTS></fx:FIBEX>`).length == 0);

    const text = someipFibex(serviceInterface("S", 1, 1,
            methods(replicate(method("m", 1, input("v", "/CommonDatatype_UINT8", 0)), 2000))), commonTypes("UINT8"));
    size_t asked;
    assert(!new SomeipServicesReader().read(text, () => ++asked > 1));
    assert(asked == 2);
}

@("SomeipServicesReader: a structure that contains itself is read, unsupported")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1, input("v", "/T/Self", 0)))),
            complexType("/T/Self", "Self", "STRUCTURE", member("again", "/T/Self", 0))));
    assert(typeAt(services, services.find(1, 1, 1).input[0]).kind == SomeipTypeKind.unsupported);
}

@("SomeipServicesReader: BOOL of a coding of A_UINT8 is a boolean; xs:boolean 0 is false")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("b", "/T/Flag", 0) ~ input("bit", "/T/Bit", 3) ~ input("le", "/CommonDatatype_UINT32", 1,
                `<fx:UTILIZATION><fx:IS-HIGH-LOW-BYTE-ORDER>0</fx:IS-HIGH-LOW-BYTE-ORDER></fx:UTILIZATION>`)
            ~ input("o", "/T/Optional", 2)))),
            commonTypes("UINT8", "UINT32") ~ commonType("/T/Flag", "BOOL", "/Coding_BOOL")
            ~ commonType("/T/Bit", "BOOLEAN", "/Coding_BIT")
            ~ complexType("/T/Optional", "Optional", "STRUCTURE",
                member("a", "/CommonDatatype_UINT8", 0, `<fx:MANDATORY>0</fx:MANDATORY>`)),
            coding("/Coding_BOOL", "BOOL", "A_UINT8", "", `<ho:BIT-LENGTH>8</ho:BIT-LENGTH>`)
            ~ coding("/Coding_BIT", "BIT", "A_UINT8", "", `<ho:BIT-LENGTH>1</ho:BIT-LENGTH>`)));
    const m = services.find(1, 1, 1);
    assert(typeAt(services, m.input[0]).kind == SomeipTypeKind.boolean);
    const bit = typeAt(services, m.input[3]);
    assert(bit.kind == SomeipTypeKind.boolean && bit.size == 1, "a boolean takes a byte, its bits told 1");
    assert(m.input[1].order == SomeipOrder.little);
    const optional = typeAt(services, m.input[2]);
    assert(optional.kind == SomeipTypeKind.structure && !optional.tagged,
        "not mandatory with no Data ID: by position (SOME/IP has no optional members without tags)");
}

@("SomeipServicesReader: Data IDs of some members only, of a union, past 12 bits: unsupported; not mandatory with none: by position")
unittest
{
    const optionalTag = dataId(1) ~ `<fx:MANDATORY>false</fx:MANDATORY>`;
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("mixed", "/T/Mixed", 0) ~ input("union", "/T/Union", 1) ~ input("optional", "/T/Optional", 2)
            ~ input("wide", "/T/Wide", 3) ~ input("bare", "/T/Bare", 4, utilization(lengthField: 0))))),
            commonTypes("UINT8")
            ~ complexType("/T/Mixed", "Mixed", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0, dataId(1))
                ~ member("b", "/CommonDatatype_UINT8", 1))
            ~ complexType("/T/Union", "Union", "UNION", member("a", "/CommonDatatype_UINT8", 0, dataId(1)))
            ~ complexType("/T/Optional", "Optional", "STRUCTURE",
                member("a", "/CommonDatatype_UINT8", 0, `<fx:MANDATORY>false</fx:MANDATORY>`))
            ~ complexType("/T/Wide", "Wide", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0, dataId(0x1000)))
            ~ complexType("/T/Bare", "Bare", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0, optionalTag))));
    const m = services.find(1, 1, 1);
    with (SomeipTypeKind)
    {
        assert(typeAt(services, m.input[0]).kind == unsupported, "Data IDs for all members or none");
        assert(typeAt(services, m.input[1]).kind == unsupported, "a union selects by its type field");
        assert(typeAt(services, m.input[2]).kind == structure, "optional with no tag: by position");
        assert(typeAt(services, m.input[3]).kind == unsupported, "a Data ID has 12 bits");
    }
    assert(m.input[4].type == SomeipValue.noType, "a tagged structure must have a length field");
}

@("SomeipServicesReader: members of a tagged structure and tagged parameters sorted by Data ID; some parameters only: none decoded")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(
            method("tagged", 1, input("x", "/CommonDatatype_UINT8", 0, dataId(9))
                ~ input("y", "/CommonDatatype_UINT8", 1, dataId(2))),
            method("mixed", 2, input("x", "/CommonDatatype_UINT8", 0, dataId(9))
                ~ input("y", "/CommonDatatype_UINT8", 1)))),
            commonTypes("UINT8")));
    const tagged = services.find(1, 1, 1);
    assert(tagged.input[0].name == "y" && tagged.input[0].dataId == 2 && tagged.input[1].name == "x");
    const mixed = services.find(1, 1, 2);
    assert(mixed.input[0].type == SomeipValue.noType && mixed.input[1].type == SomeipValue.noType);
    assert(mixed.input[0].dataId == SomeipValue.noDataId, "decoded by position: ? from the first byte");
}

@("SomeipServicesReader: a typedef whose member has a Data ID has no tags: an array of it is read")
unittest
{
    const services = parse(someipFibex(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("a", "/T/Alias", 0, array(0, 10)) ~ input("o", "/T/Optional", 1)))),
            commonTypes("UINT8")
            ~ complexType("/T/Alias", "Alias", "TYPEDEF", member("v", "/CommonDatatype_UINT8", 0, dataId(3)))
            ~ complexType("/T/Optional", "Optional", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0, notMandatory)
                ~ member("b", "/T/Alias", 1))));
    const m = services.find(1, 1, 1);
    assert(m.input[0].type != SomeipValue.noType, "an array of a typedef takes bytes");
    const typedef_ = typeAt(services, m.input[0]);
    assert(typedef_.kind == SomeipTypeKind.typedef_ && !typedef_.tagged);
    assert(typedef_.members[0].dataId == SomeipValue.noDataId, "a typedef sends no tag");
    const optional = typeAt(services, m.input[1]);
    assert(optional.kind == SomeipTypeKind.structure && !optional.tagged);
    assert(optional.members[0].name == "a" && optional.members[1].name == "b", "by position");
}
