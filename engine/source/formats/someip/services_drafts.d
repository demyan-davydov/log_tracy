//! The drafts of SOME/IP services as a reader of descriptions fills them (references by the IDs
//! of the file: a type, a coding) and the model they make (formats/someip/services): the
//! references resolved across all the files read, the parameters by position, the sizes of
//! the length, type and array fields SOME/IP has by default where not told, a field as the
//! methods of its getter, setter and notifier. A bit field is read as its whole type (SOME/IP
//! sends it so). A structure whose members all have a Data ID is tagged (tag, length, value),
//! and so are parameters that all have one; only a tagged one may be not mandatory (left out),
//! one without a Data ID is taken as mandatory. A typedef sends no tag: a Data ID of its member
//! is dropped. Data IDs of some members only or of a union, a field of length of no whole bytes,
//! more bits than a type has or a type of no known kind is unsupported: a payload is decoded up
//! to it.
module formats.someip.services_drafts;

import formats.someip.services;

//! A dimension of an array declaration
struct DimensionDraft
{
    uint number;
    uint minimum, maximum;
    bool hasMinimum, hasMaximum;
}

//! A parameter, a member, the value of a field
struct ValueDraft
{
    string name;
    string typeRef;
    uint position;
    int bigEndian = -1; // not told
    int lengthField = -1, arrayLengthField = -1, typeField = -1; // bits, -1 not told
    uint bitLength;
    uint bitAlignment; // of what follows it, 0 not told; of whole bytes, 256 at most, else taken as not told
    DimensionDraft[] dimensions;
    long dataId = -1; // of its tag (DATA-ID), -1 for none
    bool optional; // not mandatory
}

//! A method or an event
struct MethodDraft
{
    string name;
    uint id;
    bool hasId;
    ValueDraft[] input, output;
}

//! A field: its value, the IDs of its accessors (-1 for none)
struct FieldDraft
{
    ValueDraft value;
    int getter = -1, setter = -1, notifier = -1;
}

//! A service interface
struct ServiceDraft
{
    string name;
    uint id;
    bool hasId;
    uint major;
    MethodDraft[] methods;
    FieldDraft[] fields;
}

//! A data type: of its xsi:type, its coding, its members or elements
struct TypeDraft
{
    string name;
    string kind; // of xsi:type, without its prefix
    string codingRef;
    string complexClass;
    ValueDraft[] members;
    SomeipEnumElement[] elements;
}

//! A coding: its name, the attributes of its coded type
struct CodingDraft
{
    string name;
    string baseType, category, encoding, byteOrderMark, termination; // of the CODED-TYPE
    uint bitLength;
}

//! @brief The services of `services`, their types `types` by their ID (in the order of
//! `typeIds`: their indices) and the codings they refer to
immutable(SomeipServices) buildServices(const(ServiceDraft)[] services, const TypeDraft[string] types,
    const(string)[] typeIds, const CodingDraft[string] codings)
{
    return Builder(types, codings).build(services, typeIds);
}

private:

struct Builder
{
    const TypeDraft[string] _types;
    const CodingDraft[string] _codings;
    SomeipType[] _shallow; // of each type by its index: its kind and size, no members

    immutable(SomeipServices) build(const(ServiceDraft)[] services, const(string)[] typeIds)
    {
        SomeipServicesBuilder b;
        uint[string] indices;
        foreach (id; typeIds)
            indices[id] = b.addType(SomeipType.init);
        // Taken once: a value refers to a type by its kind and size, however many refer to it
        foreach (id; typeIds)
            _shallow ~= typeOf(_types[id], null, false);
        foreach (id; typeIds)
            b.type(indices[id]) = typeOf(_types[id], indices);
        foreach (ref s; services)
        {
            if (!s.hasId || s.id > ushort.max)
                continue;
            void add(uint id, string name, SomeipValue[] input, SomeipValue[] output)
            {
                if (id <= ushort.max)
                    b.addMethod(SomeipMethod(cast(ushort) s.id, cast(ubyte) s.major, cast(ushort) id,
                            s.name, name, input, output));
            }

            foreach (ref m; s.methods)
                if (m.hasId)
                    add(m.id, m.name, parametersOf(m.input, indices), parametersOf(m.output, indices));
            foreach (ref f; s.fields)
            {
                auto value = parametersOf([f.value], indices);
                if (f.getter >= 0)
                    add(f.getter, f.value.name ~ ".get", null, value);
                if (f.setter >= 0)
                    add(f.setter, f.value.name ~ ".set", value, value);
                if (f.notifier >= 0)
                    add(f.notifier, f.value.name, value, null);
            }
        }
        return b.finish();
    }

    // The type of `t`, its members referring to the types by `indices`; without them if not
    // `withMembers` (its kind and size only: no recursion through the types it contains)
    SomeipType typeOf(ref const TypeDraft t, const uint[string] indices, bool withMembers = true)
    {
        SomeipType type;
        type.name = t.name;
        const coding = t.codingRef in _codings;
        switch (t.kind)
        {
        case "COMMON-DATATYPE-TYPE":
            if (coding !is null && coding.baseType.length)
                baseByCoding(*coding, type);
            else
                baseByName(coding !is null ? coding.name : t.name, type);
            // No base data type is a boolean: a BOOL is coded as a byte, its bits perhaps told 1;
            // on the wire it takes a byte
            if (isBooleanName(t.name))
            {
                SomeipType base;
                baseByName(coding is null ? t.name : coding.baseType.length ? coding.baseType : coding.name, base);
                if (base.kind == SomeipTypeKind.boolean || base.kind == SomeipTypeKind.unsigned && base.size == 1)
                {
                    type.kind = SomeipTypeKind.boolean;
                    type.size = 1;
                }
            }
            break;
        case "ENUM-DATATYPE-TYPE":
            if (coding !is null && coding.baseType.length)
                baseByCoding(*coding, type);
            else if (coding !is null)
                baseByName(coding.name, type);
            if (type.kind == SomeipTypeKind.unsigned || type.kind == SomeipTypeKind.signed)
            {
                type.signed = type.kind == SomeipTypeKind.signed;
                type.kind = SomeipTypeKind.enumeration;
                if (withMembers)
                    type.elements = t.elements.dup;
            }
            else
                type.kind = SomeipTypeKind.unsupported;
            break;
        case "COMPLEX-DATATYPE-TYPE":
            switch (t.complexClass)
            {
            case "STRUCTURE":
                type.kind = SomeipTypeKind.structure;
                break;
            case "UNION":
                type.kind = SomeipTypeKind.union_;
                break;
            case "TYPEDEF":
                type.kind = t.members.length == 1 ? SomeipTypeKind.typedef_ : SomeipTypeKind.unsupported;
                break;
            default:
                break;
            }
            // Tag, length, value: of all members or none (SOME/IP); a union selects its member
            // by its type field; a typedef is another name of its member's type, sent with no tag
            // of its own: a Data ID it has is not on the wire
            const tags = type.kind == SomeipTypeKind.typedef_ ? Tags.none : tagsOf(t.members);
            if (tags == Tags.mixed || tags == Tags.all && type.kind != SomeipTypeKind.structure)
                type.kind = SomeipTypeKind.unsupported;
            type.tagged = tags == Tags.all;
            if (withMembers && type.kind != SomeipTypeKind.unsupported)
            {
                type.members = valuesOf(t.members, indices, type.tagged);
                if (type.kind == SomeipTypeKind.typedef_)
                    type.members[0].dataId = SomeipValue.noDataId;
            }
            break;
        default:
            break;
        }
        return type;
    }

    // The parameters `values`: tagged if all have a Data ID; none decoded if some have one only
    SomeipValue[] parametersOf(const(ValueDraft)[] values, const uint[string] indices)
    {
        const tags = tagsOf(values);
        auto parameters = valuesOf(values, indices, tags == Tags.all);
        if (tags == Tags.mixed)
            foreach (ref p; parameters)
            {
                p.type = SomeipValue.noType;
                p.dataId = SomeipValue.noDataId;
            }
        return parameters;
    }

    // `values` by their position; `tagged` if their tags tell their lengths
    SomeipValue[] valuesOf(const(ValueDraft)[] values, const uint[string] indices, bool tagged = false)
    {
        import std.algorithm : map, sort, SwapStrategy;
        import std.array : array;
        import std.range : iota;

        auto order = iota(values.length).array;
        sort!((a, b) => values[a].position < values[b].position, SwapStrategy.stable)(order);
        return order.map!(i => valueOf(values[i], indices, tagged)).array;
    }

    // The value of `v`, its fields of their sizes as SOME/IP has them by default if not told;
    // `tagged`: a member of a tagged structure or a tagged parameter, its tag tells the length of
    // it (of its outer dimension), its own length field may be told none (SOME/IP)
    SomeipValue valueOf(ref const ValueDraft v, const uint[string] indices, bool tagged = false)
    {
        import std.algorithm : sort, SwapStrategy;

        SomeipValue value;
        value.name = v.name;
        value.order = v.bigEndian < 0 ? SomeipOrder.inherited : v.bigEndian ? SomeipOrder.big : SomeipOrder.little;
        if (v.dataId >= 0 && v.dataId <= maxDataId)
            value.dataId = cast(ushort) v.dataId;
        // Only a tagged one may be left out (SOME/IP)
        value.optional = tagged && v.optional;
        // Tags tell where a value is: none is padded (SOME/IP)
        if (!tagged && v.bitAlignment <= 256 && v.bitAlignment % 8 == 0)
            value.alignment = cast(ubyte)(v.bitAlignment / 8);
        const index = v.typeRef in indices;
        if (index is null)
            return value; // noType
        const shallow = &_shallow[*index];
        const kind = shallow.kind;
        bool ok = true;
        ubyte bytesOf(int bits, int byDefault)
        {
            const size = bits < 0 ? byDefault : bits;
            if (size != 0 && size != 8 && size != 16 && size != 32)
                ok = false;
            return cast(ubyte)(size / 8);
        }

        switch (kind)
        {
        case SomeipTypeKind.text:
            // A fixed one has a length field only if told (SOME/IP before R20-11 had none);
            // its length is the value's, else its coding's
            value.lengthField = bytesOf(v.lengthField, shallow.fixedLength ? 0 : 32);
            value.length = v.bitLength ? v.bitLength / 8 : shallow.length;
            break;
        case SomeipTypeKind.structure:
            // A tagged one has a length field (SOME/IP), its members' of wire type 4 its size
            value.lengthField = bytesOf(v.lengthField, shallow.tagged ? 32 : 0);
            if (shallow.tagged && !value.lengthField && !(tagged && !v.dimensions.length))
                ok = false;
            break;
        case SomeipTypeKind.union_:
            value.lengthField = bytesOf(v.lengthField, 32);
            value.typeField = bytesOf(v.typeField, 32);
            break;
        case SomeipTypeKind.boolean, SomeipTypeKind.unsigned, SomeipTypeKind.signed,
                SomeipTypeKind.enumeration:
            // A bit field is sent as its whole type (SOME/IP); more bits than it has: unknown
            if (v.bitLength > shallow.size * 8)
                ok = false;
            break;
        case SomeipTypeKind.floating:
            // Bit fields are integers: a float of other bits is unknown
            if (v.bitLength && v.bitLength != shallow.size * 8)
                ok = false;
            break;
        default:
            break;
        }

        auto dimensions = v.dimensions.dup;
        sort!((a, b) => a.number < b.number, SwapStrategy.stable)(dimensions);
        static bool isFixed(ref const DimensionDraft d)
        {
            return d.hasMinimum && d.hasMaximum && d.minimum == d.maximum;
        }

        // The one size told is of the dynamic dimensions, if any
        bool allFixed = true;
        foreach (ref d; dimensions)
            allFixed = allFixed && isFixed(d);
        foreach (i, d; dimensions)
        {
            // A fixed one has a length field only if told; a dynamic one must have one (SOME/IP):
            // told none, its count is unknown
            const fixed = isFixed(d);
            const lengthField = bytesOf(fixed && !allFixed ? -1 : v.arrayLengthField, fixed ? 0 : 32);
            if (!fixed && !lengthField && !(tagged && i == 0))
                ok = false;
            value.dimensions ~= SomeipDimension(fixed ? d.maximum : 0, lengthField, fixed);
        }
        if (ok)
            value.type = *index;
        return value;
    }
}

// `type` of the base type of a coded type: A_UINT16, A_UNICODE2STRING...
void baseByCoding(ref const CodingDraft coding, ref SomeipType type)
{
    import std.algorithm : canFind;
    import std.uni : toUpper;

    baseByName(coding.baseType, type);
    if (type.kind == SomeipTypeKind.text)
    {
        const encoding = coding.encoding.toUpper;
        type.encoding = encoding.canFind("16") || encoding.canFind("UCS") ? SomeipEncoding.utf16 : SomeipEncoding.utf8;
        type.byteOrderMark = coding.byteOrderMark == "EXPLICIT";
        type.terminated = coding.termination == "ZERO";
        type.fixedLength = coding.category == "STANDARD-LENGTH-TYPE";
        // The length of the string, unless the bits are those of a character (as some files may mean)
        if (type.fixedLength && coding.bitLength > 16)
            type.length = coding.bitLength / 8;
    }
    else if (type.kind == SomeipTypeKind.floating ? coding.bitLength && coding.bitLength != type.size * 8
            : coding.bitLength > type.size * 8)
        type.kind = SomeipTypeKind.unsupported; // a bit field is sent as its whole type (SOME/IP)
}

alias maxDataId = SomeipValue.maxDataId;

// Whether values have a Data ID
enum Tags
{
    none,
    all,
    mixed, //< some only, or one past 12 bits
}

// A value not mandatory without a Data ID is taken as mandatory: with no tags SOME/IP has no
// optional members (a non-extensible structure), it is sent
Tags tagsOf(const(ValueDraft)[] values) pure nothrow @nogc @safe
{
    size_t tagged;
    foreach (ref v; values)
    {
        if (v.dataId > maxDataId)
            return Tags.mixed;
        if (v.dataId >= 0)
            tagged++;
    }
    return !tagged ? Tags.none : tagged == values.length ? Tags.all : Tags.mixed;
}

// `type` of the base type of its name: UINT8, A_INT32, FLOAT64, BOOL, STRINGUTF8DYNAMIC...
void baseByName(string name, ref SomeipType type)
{
    import std.algorithm : canFind, skipOver;
    import std.uni : toUpper;

    auto n = name.toUpper;
    n.skipOver("A_");
    switch (n)
    {
    case "BOOL", "BOOLEAN":
        type.kind = SomeipTypeKind.boolean;
        type.size = 1;
        return;
    case "UINT8", "UINT16", "UINT32", "UINT64":
        type.kind = SomeipTypeKind.unsigned;
        type.size = cast(ubyte)(bitsOf(n[4 .. $]) / 8);
        return;
    case "INT8", "INT16", "INT32", "INT64":
        type.kind = SomeipTypeKind.signed;
        type.size = cast(ubyte)(bitsOf(n[3 .. $]) / 8);
        return;
    case "SINT8", "SINT16", "SINT32", "SINT64":
        type.kind = SomeipTypeKind.signed;
        type.size = cast(ubyte)(bitsOf(n[4 .. $]) / 8);
        return;
    case "FLOAT32", "FLOAT64":
        type.kind = SomeipTypeKind.floating;
        type.size = cast(ubyte)(bitsOf(n[5 .. $]) / 8);
        return;
    case "UNICODE2STRING", "ASCIISTRING":
        type.kind = SomeipTypeKind.text;
        return;
    default:
        break;
    }
    // A string named by its encoding and length: STRINGUTF8DYNAMIC, STRING_UTF16_FIXED
    if (n.canFind("STRING"))
    {
        type.kind = SomeipTypeKind.text;
        type.encoding = n.canFind("16") ? SomeipEncoding.utf16 : SomeipEncoding.utf8;
        type.fixedLength = n.canFind("FIXED");
    }
}


// Whether `name` is of a boolean: BOOL, BOOLEAN, A_BOOL
bool isBooleanName(string name)
{
    import std.algorithm : skipOver;
    import std.uni : toUpper;

    auto n = name.toUpper;
    n.skipOver("A_");
    return n == "BOOL" || n == "BOOLEAN";
}

// The number of bits at the end of a type's name: "16" of UINT16
ubyte bitsOf(string digits) pure @safe
{
    import std.conv : ConvException, to;

    try
        return digits.to!ubyte;
    catch (ConvException)
        return 0;
}
