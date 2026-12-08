//! The payload of a SOME/IP message decoded by the description of its method
//! (formats/someip/services): its parameters as `{Name: value, Struct: {A: 1}, Array: [1, 2]}`,
//! an enumeration as `ON (1)`, a string in quotes. Which parameters a message carries is its
//! type's: the input ones of a request or a notification, the return ones of a response E_OK;
//! an error, a response of another code and a segment of SOME/IP-TP are not decoded. What can't
//! be decoded (a value that doesn't fit, an unsupported type, the limits reached) is `?`, the
//! bytes from there on after `+` in hex, as are the bytes no parameter takes. Allocates nothing;
//! a payload built to hang it is cut by a depth and a count of values, and reading stops once
//! the line is full (`full` of the builder): a record of thousands of messages costs no more.
module formats.someip.payload;

import formats.someip.services;
import utils.short_line : ShortLine;

//! How deep values are read inside each other (structures, arrays)
enum size_t maxSomeipDepth = 32;

//! How many values of one payload are read at most
enum size_t maxSomeipValues = 4096;

//! @brief The parameters a message of `type` (with `returnCode`) carries by its `method`
//! @returns false if its payload is not decoded by them: an error, a response not E_OK, a
//! segment of SOME/IP-TP, a type of no name
bool describedValues(ubyte type, ubyte returnCode, ref const SomeipMethod method,
    out const(SomeipValue)[] values) pure nothrow @nogc @safe
{
    switch (type)
    {
    case 0x00, 0x01, 0x02: // Request, RequestNoReturn, Notification
        values = method.input;
        return true;
    case 0x80: // Response
        values = method.output;
        return returnCode == 0;
    default:
        return false;
    }
}

//! Appends `payload` as the `values` of `services` it carries, the bytes not taken after `+`
void appendSomeipValues(Builder)(ref Builder builder, const SomeipServices services,
    const(SomeipValue)[] values, const(ubyte)[] payload) nothrow @nogc
{
    auto decoder = Decoder!Builder(&builder, services.types, payload);
    const(ubyte)[] data = payload;
    const rest = decoder.members(values, data, true, 0, true) ? data : payload[decoder.stoppedAt .. $];
    if (rest.length)
    {
        builder.appendAscii("+");
        builder.appendHex(cast(const(char)[]) rest);
    }
}

private:

struct Decoder(Builder)
{
    Builder* builder;
    const(SomeipType)[] types;
    const(ubyte)[] whole; // the payload: where reading stopped is told in it
    size_t stoppedAt;
    size_t values;

    // Appends `{name: value, ...}` of `members`, taking their bytes from `data`; false if one
    // can't be read (its value `?`, the braces closed)
    bool members(const(SomeipValue)[] members, ref const(ubyte)[] data, bool big, size_t depth, bool separated) nothrow @nogc
    {
        builder.appendAscii("{", separated);
        bool ok = true;
        foreach (i, ref m; members)
        {
            if (i)
                builder.appendAscii(",", false);
            builder.appendUtf8(m.name, i != 0);
            builder.appendAscii(":", false);
            if (!value(m, data, big, depth, 0, true))
            {
                ok = false;
                break;
            }
        }
        builder.appendAscii("}", false);
        return ok;
    }

    // Appends the value `v` (its array of dimension `dimension` and those inside), taking its
    // bytes from `data`; false if it can't be read: `?` appended
    bool value(ref const SomeipValue v, ref const(ubyte)[] data, bool big, size_t depth,
        size_t dimension, bool separated) nothrow @nogc
    {
        // A full line shows no more: the values of a long record are not walked for nothing
        if (builder.full || ++values > maxSomeipValues || depth > maxSomeipDepth)
            return failed(data, separated);
        const own = v.order == SomeipOrder.inherited ? big : v.order == SomeipOrder.big;
        // An array of elements of no type is read: empty, it is [] (formats/someip/services)
        if (dimension < v.dimensions.length)
            return array(v, data, own, depth, dimension, separated);
        if (v.type >= types.length)
            return failed(data, separated);
        const t = &types[v.type];
        final switch (t.kind)
        {
        case SomeipTypeKind.unsupported:
            return failed(data, separated);
        case SomeipTypeKind.boolean, SomeipTypeKind.unsigned, SomeipTypeKind.signed,
                SomeipTypeKind.floating, SomeipTypeKind.enumeration:
            return number(*t, data, own, separated);
        case SomeipTypeKind.text:
            return text(*t, v, data, own, separated);
        case SomeipTypeKind.structure:
            if (!v.lengthField)
                return members(t.members, data, own, depth + 1, separated);
            const(ubyte)[] inner;
            if (!lengthed(v.lengthField, data, own, inner))
                return failed(data, separated);
            return members(t.members, inner, own, depth + 1, separated);
        case SomeipTypeKind.union_:
            return union_(*t, v, data, own, depth, separated);
        case SomeipTypeKind.typedef_:
            return value(t.members[0], data, own, depth + 1, 0, separated);
        }
    }

    // `[element, ...]` of dimension `dimension`: a fixed count, or the elements in the bytes
    // its length field tells
    bool array(ref const SomeipValue v, ref const(ubyte)[] data, bool big, size_t depth,
        size_t dimension, bool separated) nothrow @nogc
    {
        const d = v.dimensions[dimension];
        // Neither of a count nor of a length field: how many elements is unknown
        if (!d.lengthField && !d.fixed)
            return failed(data, separated);
        const(ubyte)[] inner;
        if (d.lengthField && !lengthed(d.lengthField, data, big, inner))
            return failed(data, separated);
        builder.appendAscii("[", separated);
        bool ok = true;
        if (d.lengthField && d.fixed)
        {
            // Its elements from the bytes of its length, those past them skipped
            foreach (i; 0 .. d.maximum)
            {
                if (i)
                    builder.appendAscii(",", false);
                if (!value(v, inner, big, depth + 1, dimension + 1, i != 0))
                {
                    ok = false;
                    break;
                }
            }
        }
        else if (d.lengthField)
        {
            // Every element takes bytes (formats/someip/services): the loop ends
            for (size_t i; inner.length && ok; i++)
            {
                if (i)
                    builder.appendAscii(",", false);
                ok = value(v, inner, big, depth + 1, dimension + 1, i != 0);
            }
        }
        else
        {
            foreach (i; 0 .. d.maximum)
            {
                if (i)
                    builder.appendAscii(",", false);
                if (!value(v, data, big, depth + 1, dimension + 1, i != 0))
                {
                    ok = false;
                    break;
                }
            }
        }
        builder.appendAscii("]", false);
        return ok;
    }

    // A union: its length (of the member's bytes only), its type (the number of its member, 0
    // for none), its member. With no length field, a type of no member leaves its bytes unknown:
    // `?`, the union's bytes in the rest
    bool union_(ref const SomeipType t, ref const SomeipValue v, ref const(ubyte)[] data, bool big,
        size_t depth, bool separated) nothrow @nogc
    {
        const(ubyte)[] after = data;
        ulong length;
        ulong selector;
        if (!unsignedOf(v.lengthField, after, big, length) || !unsignedOf(v.typeField, after, big, selector))
            return failed(data, separated);
        const(ubyte)[] inner = after;
        if (v.lengthField)
        {
            if (length > after.length)
                return failed(data, separated);
            inner = after[0 .. cast(size_t) length];
            after = after[cast(size_t) length .. $];
        }
        if (selector == 0 || selector > t.members.length)
        {
            if (selector != 0 && !v.lengthField)
                return failed(data, separated);
            ShortLine type;
            type.put("(type ").dec(selector).put(")");
            builder.appendAscii(type.text, separated);
            data = v.lengthField ? after : inner;
            return true;
        }
        const member = &t.members[cast(size_t) selector - 1];
        builder.appendAscii("{", separated);
        builder.appendUtf8(member.name, false);
        builder.appendAscii(":", false);
        const ok = value(*member, inner, big, depth + 1, 0, true);
        builder.appendAscii("}", false);
        data = v.lengthField ? after : inner;
        return ok;
    }

    // A boolean, a number, an enumeration
    bool number(ref const SomeipType t, ref const(ubyte)[] data, bool big, bool separated) nothrow @nogc
    {
        ulong raw;
        if (!unsignedOf(t.size, data, big, raw))
            return failed(data, separated);
        ShortLine line;
        final switch (t.kind)
        {
        case SomeipTypeKind.boolean:
            if (raw <= 1)
                line.put(raw ? "true" : "false");
            else
                line.dec(raw);
            break;
        case SomeipTypeKind.unsigned:
            line.dec(raw);
            break;
        case SomeipTypeKind.signed:
            putSigned(line, signExtended(raw, t.size));
            break;
        case SomeipTypeKind.floating:
            putFloat(line, raw, t.size);
            break;
        case SomeipTypeKind.enumeration:
            // A signed one's elements are sign-extended (formats/someip/services)
            const value = t.signed ? cast(ulong) signExtended(raw, t.size) : raw;
            if (const e = elementOf(t.elements, value))
            {
                builder.appendUtf8(e.name, separated);
                line.put("(");
                putEnumValue(line, value, t.signed);
                line.put(")");
                builder.appendAscii(line.text);
                return true;
            }
            putEnumValue(line, value, t.signed);
            break;
        case SomeipTypeKind.unsupported, SomeipTypeKind.text, SomeipTypeKind.structure,
                SomeipTypeKind.union_, SomeipTypeKind.typedef_:
            return failed(data, separated);
        }
        builder.appendAscii(line.text, separated);
        return true;
    }

    // A string in quotes: of a fixed length or of its length field, up to its first zero
    bool text(ref const SomeipType t, ref const SomeipValue v, ref const(ubyte)[] data, bool big, bool separated) nothrow @nogc
    {
        const start = data;
        const(ubyte)[] bytes;
        if (v.lengthField)
        {
            // A fixed one longer than its length is malformed, a shorter one taken (SOME/IP)
            if (!lengthed(v.lengthField, data, big, bytes))
                return failed(data, separated);
            if (t.fixedLength && v.length && bytes.length > v.length)
            {
                data = start;
                return failed(data, separated);
            }
        }
        else if (t.fixedLength && v.length && v.length <= data.length)
        {
            bytes = data[0 .. v.length];
            data = data[v.length .. $];
        }
        else
            return failed(data, separated);

        builder.appendAscii(`"`, separated);
        if (t.encoding == SomeipEncoding.utf8)
        {
            if (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF)
                bytes = bytes[3 .. $];
            foreach (i, b; bytes)
                if (b == 0)
                {
                    bytes = bytes[0 .. i];
                    break;
                }
            builder.appendUtf8(cast(const(char)[]) bytes, false);
        }
        else
            appendUtf16(bytes, big);
        builder.appendAscii(`"`, false);
        return true;
    }

    // UTF-16 of `big` order unless its byte order mark tells, up to its first zero, as UTF-8
    void appendUtf16(const(ubyte)[] bytes, bool big) nothrow @nogc
    {
        if (bytes.length >= 2 && (bytes[0] == 0xFE && bytes[1] == 0xFF || bytes[0] == 0xFF && bytes[1] == 0xFE))
        {
            big = bytes[0] == 0xFE;
            bytes = bytes[2 .. $];
        }
        char[256] chunk;
        size_t length;
        for (size_t at; at + 1 < bytes.length; at += 2)
        {
            uint unit = big ? bytes[at] << 8 | bytes[at + 1] : bytes[at + 1] << 8 | bytes[at];
            if (unit == 0)
                break;
            dchar c = unit;
            if (unit >= 0xD800 && unit < 0xDC00 && at + 3 < bytes.length)
            {
                const low = big ? bytes[at + 2] << 8 | bytes[at + 3] : bytes[at + 3] << 8 | bytes[at + 2];
                if (low >= 0xDC00 && low < 0xE000)
                {
                    c = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
                    at += 2;
                }
                else
                    c = 0xFFFD;
            }
            else if (unit >= 0xD800 && unit < 0xE000)
                c = 0xFFFD;
            if (length + 4 > chunk.length)
            {
                builder.appendUtf8(chunk[0 .. length], false);
                length = 0;
            }
            length += encodeUtf8(c, chunk[length .. $]);
        }
        builder.appendUtf8(chunk[0 .. length], false);
    }

    // The bytes a length field of `size` bytes before them tells, taken from `data`
    bool lengthed(size_t size, ref const(ubyte)[] data, bool big, out const(ubyte)[] inner) nothrow @nogc
    {
        const start = data;
        ulong length;
        if (!unsignedOf(size, data, big, length) || length > data.length)
        {
            data = start;
            return false;
        }
        inner = data[0 .. cast(size_t) length];
        data = data[cast(size_t) length .. $];
        return true;
    }

    // `?` for a value that can't be read: the bytes from `data` on are the rest
    bool failed(const(ubyte)[] data, bool separated) nothrow @nogc
    {
        builder.appendAscii("?", separated);
        stoppedAt = data.ptr - whole.ptr;
        if (stoppedAt > whole.length)
            stoppedAt = whole.length;
        return false;
    }
}

// The first element of value `value` of `elements` (by their value: a binary search), null if none
const(SomeipEnumElement)* elementOf(const(SomeipEnumElement)[] elements, ulong value) pure nothrow @nogc @safe
{
    size_t low = 0, high = elements.length;
    while (low < high)
    {
        const middle = low + (high - low) / 2;
        if (elements[middle].value < value)
            low = middle + 1;
        else
            high = middle;
    }
    return low < elements.length && elements[low].value == value ? &elements[low] : null;
}

// An unsigned number of `size` bytes (0 to 8), taken from `data`
bool unsignedOf(size_t size, ref const(ubyte)[] data, bool big, out ulong value) pure nothrow @nogc @safe
{
    if (size > 8 || size > data.length)
        return false;
    foreach (i; 0 .. size)
        value = value << 8 | data[big ? i : size - 1 - i];
    data = data[size .. $];
    return true;
}

long signExtended(ulong raw, size_t size) pure nothrow @nogc @safe
{
    const shift = 64 - size * 8;
    return shift >= 64 ? 0 : cast(long)(raw << shift) >> shift;
}

void putSigned(ref ShortLine line, long value) pure nothrow @nogc
{
    if (value < 0)
        line.put("-").dec(0UL - cast(ulong) value);
    else
        line.dec(value);
}

void putEnumValue(ref ShortLine line, ulong value, bool signed) pure nothrow @nogc
{
    if (signed)
        putSigned(line, cast(long) value);
    else
        line.dec(value);
}

void putFloat(ref ShortLine line, ulong raw, size_t size) nothrow @nogc @trusted
{
    import core.stdc.stdio : snprintf;

    char[64] text;
    int written;
    if (size == 4)
    {
        uint bits = cast(uint) raw;
        written = snprintf(text.ptr, text.length, "%.7g", cast(double)*cast(float*)&bits);
    }
    else if (size == 8)
        written = snprintf(text.ptr, text.length, "%.15g", *cast(double*)&raw);
    if (written > 0 && written < text.length)
        line.put(text[0 .. written]);
    else
        line.put("?");
}

// `c` as UTF-8 into `to` (4 bytes at least): the count of bytes
size_t encodeUtf8(dchar c, char[] to) pure nothrow @nogc @safe
{
    if (c < 0x80)
    {
        to[0] = cast(char) c;
        return 1;
    }
    if (c < 0x800)
    {
        to[0] = cast(char)(0xC0 | c >> 6);
        to[1] = cast(char)(0x80 | c & 0x3F);
        return 2;
    }
    if (c < 0x10000)
    {
        to[0] = cast(char)(0xE0 | c >> 12);
        to[1] = cast(char)(0x80 | c >> 6 & 0x3F);
        to[2] = cast(char)(0x80 | c & 0x3F);
        return 3;
    }
    to[0] = cast(char)(0xF0 | c >> 18);
    to[1] = cast(char)(0x80 | c >> 12 & 0x3F);
    to[2] = cast(char)(0x80 | c >> 6 & 0x3F);
    to[3] = cast(char)(0x80 | c & 0x3F);
    return 4;
}

// ─── Tests ────────────────────────────────────────────────────────────────────

version (unittest)
{
    import formats.someip.services_fibex : SomeipServicesReader;
    import formats.someip.testing_utils;
    import log_core.log_message : LogMessage;

    immutable(SomeipServices) servicesOf(string interfaces, string datatypes = "", string codings = "")
    {
        auto reader = new SomeipServicesReader;
        reader.read(someipFibex(interfaces, datatypes, codings));
        return reader.finish();
    }

    // The text of `payload` as the input parameters `inputs` of a method of the types
    // `datatypes` decode it
    string decoded(string inputs, string datatypes, const(ubyte)[] payload, string codings = "")
    {
        const services = servicesOf(serviceInterface("S", 1, 1, methods(method("m", 1, inputs))),
                datatypes, codings);
        return textOf(services, services.find(1, 1, 1).input, payload);
    }

    string textOf(const SomeipServices services, const(SomeipValue)[] values, const(ubyte)[] payload)
    {
        LogMessage!char msg;
        msg.beginRecord();
        auto builder = msg.payloadBuilder();
        appendSomeipValues(builder, services, values, payload);
        builder.storePayload();
        return msg.payloadText.idup;
    }

    enum numbers = commonTypes("BOOL", "UINT8", "UINT16", "UINT32", "UINT64", "INT8", "INT16",
            "INT32", "INT64", "FLOAT32", "FLOAT64");

    import std.conv : to;

    ubyte[] bytes(const(int)[] values...)
    {
        ubyte[] b;
        foreach (v; values)
            b ~= cast(ubyte) v;
        return b;
    }
}

@("appendSomeipValues: numbers of every size, big-endian unless told, signed and floats")
unittest
{
    const inputs = input("b", "/CommonDatatype_BOOL", 0) ~ input("u8", "/CommonDatatype_UINT8", 1)
        ~ input("u16", "/CommonDatatype_UINT16", 2) ~ input("le", "/CommonDatatype_UINT32", 3, utilization(false))
        ~ input("i8", "/CommonDatatype_INT8", 4) ~ input("i64", "/CommonDatatype_INT64", 5)
        ~ input("f", "/CommonDatatype_FLOAT32", 6) ~ input("d", "/CommonDatatype_FLOAT64", 7);
    const payload = bytes(1, 200, 0x12, 0x34, 0x78, 0x56, 0x34, 0x12, 0xFE)
        ~ bytes(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFD)
        ~ bytes(0x3F, 0xC0, 0, 0) ~ bytes(0xC0, 0x04, 0, 0, 0, 0, 0, 0);
    assert(decoded(inputs, numbers, payload)
        == "{b: true, u8: 200, u16: 4660, le: 305419896, i8: -2, i64: -3, f: 1.5, d: -2.5}");
}

@("appendSomeipValues: the payload of a sample event, a timestamp of 8 bytes")
unittest
{
    assert(decoded(input("Timestamp", "/CommonDatatype_INT64", 0, utilization()), numbers,
        bytes(0, 0, 0x01, 0x8C, 0, 0, 0, 0x2A)) == "{Timestamp: 1700807049258}");
}

@("appendSomeipValues: a structure, an enumeration of a name and of none, a typedef")
unittest
{
    const types = numbers ~ complexType("/T/Point", "Point", "STRUCTURE",
            member("x", "/CommonDatatype_INT16", 0) ~ member("y", "/CommonDatatype_INT16", 1))
        ~ enumType("/T/Mode", "Mode", "/Coding_UINT8", "1", "ON", "2", "OFF")
        ~ complexType("/T/Alias", "Alias", "TYPEDEF", member("v", "/CommonDatatype_UINT8", 0));
    const inputs = input("p", "/T/Point", 0) ~ input("m", "/T/Mode", 1) ~ input("n", "/T/Mode", 2)
        ~ input("a", "/T/Alias", 3);
    assert(decoded(inputs, types, bytes(0, 1, 0xFF, 0xFF, 1, 7, 9), coding("/Coding_UINT8", "UINT8"))
        == "{p: {x: 1, y: -1}, m: ON (1), n: 7, a: 9}");
}

@("appendSomeipValues: arrays fixed, dynamic of their length in bytes, of two dimensions")
unittest
{
    const inputs = input("fixed", "/CommonDatatype_UINT8", 0, array(3, 3))
        ~ input("dynamic", "/CommonDatatype_UINT16", 1, array(0, 10) ~ utilization(arrayLengthField: 8))
        ~ input("empty", "/CommonDatatype_UINT8", 2, array(0, 10))
        ~ input("matrix", "/CommonDatatype_UINT8", 3, `<fx:ARRAY-DECLARATION>` ~ dimension(1, -1, 5)
            ~ dimension(2, 2, 2) ~ `</fx:ARRAY-DECLARATION>` ~ utilization(arrayLengthField: 8));
    const payload = bytes(1, 2, 3, 4, 0, 10, 0, 20, 0, 0, 0, 0, 4, 1, 2, 3, 4);
    assert(decoded(inputs, numbers, payload)
        == "{fixed: [1, 2, 3], dynamic: [10, 20], empty: [], matrix: [[1, 2], [3, 4]]}");
}

@("appendSomeipValues: strings UTF-8 and UTF-16 by their byte order marks, fixed and of a length field")
unittest
{
    const types = commonType("/T/Fixed", "STRINGUTF8FIXED", "/C/Fixed")
        ~ commonType("/T/Utf8", "STRINGUTF8DYNAMIC", "/C/Utf8")
        ~ commonType("/T/Utf16", "STRINGUTF16DYNAMIC", "/C/Utf16");
    const codings = stringCoding("/C/Fixed", "UTF-8", "STANDARD-LENGTH-TYPE")
        ~ stringCoding("/C/Utf8", "UTF-8", "LEADING-LENGTH-INFO-TYPE", "EXPLICIT", "ZERO")
        ~ stringCoding("/C/Utf16", "UTF-16", "LEADING-LENGTH-INFO-TYPE", "EXPLICIT", "ZERO");
    const inputs = input("fixed", "/T/Fixed", 0, utilization(bitLength: 40))
        ~ input("utf8", "/T/Utf8", 1, utilization(lengthField: 8))
        ~ input("be", "/T/Utf16", 2, utilization(lengthField: 8))
        ~ input("le", "/T/Utf16", 3, utilization(lengthField: 8))
        ~ input("pair", "/T/Utf16", 4, utilization(lengthField: 8));
    const payload = cast(const(ubyte)[]) "ab\0\0\0" ~ bytes(6, 0xEF, 0xBB, 0xBF, 0xD0, 0xAF, 0)
        ~ bytes(6, 0xFE, 0xFF, 0, 'h', 0, 0) ~ bytes(4, 0xFF, 0xFE, 'i', 0)
        ~ bytes(6, 0xFE, 0xFF, 0xD8, 0x3D, 0xDE, 0x00);
    assert(decoded(inputs, types, payload, codings)
        == `{fixed: "ab", utf8: "Я", be: "h", le: "i", pair: "😀"}`);
}

@("appendSomeipValues: a union by its type field, of a type of no member, a structure of a length field")
unittest
{
    const types = numbers ~ complexType("/T/Union", "Union", "UNION",
            member("small", "/CommonDatatype_UINT8", 0) ~ member("big", "/CommonDatatype_UINT32", 1))
        ~ complexType("/T/Sized", "Sized", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0));
    const inputs = input("u", "/T/Union", 0, utilization(lengthField: 8, typeField: 8))
        ~ input("none", "/T/Union", 1, utilization(lengthField: 8, typeField: 8))
        ~ input("s", "/T/Sized", 2, utilization(lengthField: 8));
    // Length, type, then the member: the length counts the member's bytes only
    const payload = bytes(4, 2, 0, 0, 1, 0) ~ bytes(0, 9) ~ bytes(3, 7, 0xEE, 0xEE);
    assert(decoded(inputs, types, payload) == "{u: {big: 256}, none: (type 9), s: {a: 7}}",
        "the bytes of a length field past the members are skipped");
}

@("appendSomeipValues: a union whose type field doesn't fit, or of an unknown type and no length field, is ? with its bytes")
unittest
{
    const types = numbers ~ complexType("/T/Union", "Union", "UNION", member("small", "/CommonDatatype_UINT8", 0));
    assert(decoded(input("u", "/T/Union", 0, utilization(lengthField: 8, typeField: 32)), types,
        bytes(2, 0xAA, 0xBB)) == "{u: ?} + 02AABB", "the rest from the union's length field");
    const inputs = input("u", "/T/Union", 0, utilization(lengthField: 0, typeField: 8))
        ~ input("x", "/CommonDatatype_UINT8", 1);
    assert(decoded(inputs, types, bytes(9, 0xAA, 5)) == "{u: ?} + 09AA05",
        "the bytes of an unknown member are not the next parameter's");
}

@("appendSomeipValues: bytes no parameter takes go after +, a value that doesn't fit is ? with the rest")
unittest
{
    const inputs = input("a", "/CommonDatatype_UINT8", 0) ~ input("b", "/CommonDatatype_UINT32", 1);
    assert(decoded(inputs, numbers, bytes(1, 0, 0, 0, 2, 0xAA, 0xBB)) == "{a: 1, b: 2} + AABB");
    assert(decoded(inputs, numbers, bytes(1, 0, 0)) == "{a: 1, b: ?} + 0000");
    const nested = complexType("/T/S", "S", "STRUCTURE", member("x", "/CommonDatatype_UINT16", 0)
            ~ member("y", "/CommonDatatype_UINT16", 1));
    assert(decoded(input("s", "/T/S", 0), numbers ~ nested, bytes(0, 1, 2)) == "{s: {x: 1, y: ?}} + 02",
        "the braces closed, the rest from where it stopped");
    assert(decoded(input("v", "/T/None", 0), numbers, bytes(1, 2)) == "{v: ?} + 0102", "a type of no description");
}

@("appendSomeipValues: a dynamic array whose length is past the payload is ?, its length field in the rest")
unittest
{
    const inputs = input("a", "/CommonDatatype_UINT8", 0, array(0, 10) ~ utilization(arrayLengthField: 8));
    assert(decoded(inputs, numbers, bytes(9, 1, 2)) == "{a: ?} + 090102");
}

@("appendSomeipValues: values past the limit of a payload are ?, values nested past the depth too")
unittest
{
    import std.algorithm : canFind;
    import std.conv : to;

    // A fixed array of a million bytes: the limit of values stops it, not the end of the payload
    const many = decoded(input("a", "/CommonDatatype_UINT8", 0, array(1_000_000, 1_000_000)), numbers,
        new ubyte[maxSomeipValues * 2]);
    assert(many.canFind(", ?]}") && many.canFind(" + "));

    // A typedef of a typedef ... deeper than the limit
    string types = numbers ~ complexType("/T/0", "T0", "TYPEDEF", member("v", "/CommonDatatype_UINT8", 0));
    foreach (i; 1 .. maxSomeipDepth + 5)
        types ~= complexType("/T/" ~ i.to!string, "T", "TYPEDEF", member("v", "/T/" ~ (i - 1).to!string, 0));
    assert(decoded(input("deep", "/T/" ~ (maxSomeipDepth + 4).to!string, 0), types, bytes(7)) == "{deep: ?} + 07");
}

@("describedValues: inputs of a request or a notification, outputs of a response E_OK, none else")
unittest
{
    const services = servicesOf(serviceInterface("S", 1, 1, methods(method("m", 1,
            input("in", "/CommonDatatype_UINT8", 0), output("out", "/CommonDatatype_UINT8", 0)))), numbers);
    const m = services.find(1, 1, 1);
    const(SomeipValue)[] values;
    assert(describedValues(0x00, 0, *m, values) && values[0].name == "in");
    assert(describedValues(0x01, 0, *m, values) && values[0].name == "in");
    assert(describedValues(0x02, 0, *m, values) && values[0].name == "in");
    assert(describedValues(0x80, 0, *m, values) && values[0].name == "out");
    assert(!describedValues(0x80, 1, *m, values), "a response not E_OK");
    assert(!describedValues(0x81, 0, *m, values), "an error");
    assert(!describedValues(0x22, 0, *m, values), "a segment of SOME/IP-TP");
}

@("appendSomeipValues: once the builder is full, values are no longer read")
unittest
{
    // Counts what is appended; full after a few: the rest of a long payload must not be walked
    static struct Counting
    {
        size_t appended;

        bool full() const pure nothrow @nogc
        {
            return appended >= 3;
        }

        void appendAscii(const(char)[], bool = true) pure nothrow @nogc
        {
            appended++;
        }

        void appendUtf8(const(char)[], bool = true) pure nothrow @nogc
        {
            appended++;
        }

        void appendHex(const(char)[]) pure nothrow @nogc
        {
            appended++;
        }
    }

    string inputs;
    foreach (i; 0 .. 4096)
        inputs ~= input("e", "/T/Empty", i);
    const services = servicesOf(serviceInterface("S", 1, 1, methods(method("m", 1, inputs))),
            complexType("/T/Empty", "Empty", "STRUCTURE", ""));
    Counting builder;
    appendSomeipValues(builder, services, services.find(1, 1, 1).input, null);
    assert(builder.appended < 10, "walked on past a full builder");
}

@("appendSomeipValues: an enumeration of many elements in any order, of one value twice: the first of the file")
unittest
{
    string[] pairs;
    foreach_reverse (i; 0 .. 1000)
        pairs ~= [i.to!string, "E" ~ i.to!string];
    pairs ~= ["5", "AGAIN"];
    const types = numbers ~ enumType("/T/Big", "Big", "/Coding_UINT16", pairs);
    assert(decoded(input("a", "/T/Big", 0, array(4, 4)), types, bytes(0, 5, 0, 0, 3, 0xE7, 0x27, 0x10),
        coding("/Coding_UINT16", "UINT16")) == "{a: [E5 (5), E0 (0), E999 (999), 10000]}");
}

@("appendSomeipValues: a union of no length field and of type 0 (no member) takes its type field")
unittest
{
    const types = numbers ~ complexType("/T/Union", "Union", "UNION", member("small", "/CommonDatatype_UINT8", 0));
    const inputs = input("u", "/T/Union", 0, array(0, 10)
            ~ utilization(lengthField: 0, typeField: 8, arrayLengthField: 8));
    assert(decoded(inputs, types, bytes(3, 0, 1, 5)) == "{u: [(type 0), {small: 5}]}");
}

@("appendSomeipValues: an enumeration of a signed base: negative values by name, unknown ones signed")
unittest
{
    const types = numbers ~ enumType("/T/Signed", "Signed", "/Coding_INT8", "-1", "INVALID", "1", "ON");
    assert(decoded(input("a", "/T/Signed", 0, array(3, 3)), types, bytes(0xFF, 1, 0xFE),
        coding("/Coding_INT8", "INT8")) == "{a: [INVALID (-1), ON (1), -2]}");
}

@("appendSomeipValues: a fixed array of a length field told: its elements, the bytes past them skipped, a missing one ?")
unittest
{
    const inputs = input("a", "/CommonDatatype_UINT8", 0, array(3, 3) ~ utilization(arrayLengthField: 8))
        ~ input("x", "/CommonDatatype_UINT8", 1);
    assert(decoded(inputs, numbers, bytes(4, 1, 2, 3, 9, 7)) == "{a: [1, 2, 3], x: 7}");
    assert(decoded(inputs, numbers, bytes(2, 1, 2, 7)) == "{a: [1, 2, ?]} + 07");
}

@("appendSomeipValues: a dynamic array told a length field of 0 bits is ?: its count unknown")
unittest
{
    const inputs = input("a", "/CommonDatatype_UINT8", 0, array(0, 10) ~ utilization(arrayLengthField: 0));
    assert(decoded(inputs, numbers, bytes(0, 0, 0, 1, 5)) == "{a: ?} + 00000001 05",
        "not a length field of 32 bits by default");
}

@("appendSomeipValues: a fixed string of its coding's length, or of a length field told: shorter taken, longer ?")
unittest
{
    const types = commonType("/T/Fixed", "Name", "/C/Fixed");
    const codings = coding("/C/Fixed", "Name", "A_UNICODE2STRING", `CATEGORY="STANDARD-LENGTH-TYPE" ENCODING="UTF-8"`,
        `<ho:BIT-LENGTH>40</ho:BIT-LENGTH>`);
    assert(decoded(input("s", "/T/Fixed", 0), types, cast(const(ubyte)[]) "ab\0\0\0", codings) == `{s: "ab"}`,
        "the length of the coding");
    const lengthed = input("s", "/T/Fixed", 0, utilization(lengthField: 8));
    assert(decoded(lengthed, types, bytes(3, 'a', 'b', 0), codings) == `{s: "ab"}`, "shorter than fixed");
    assert(decoded(lengthed, types, bytes(6, 'a', 'b', 'c', 'd', 'e', 0), codings) == "{s: ?} + 06616263 646500",
        "longer than fixed");
    const character = coding("/C/Fixed", "Name", "A_UNICODE2STRING", `CATEGORY="STANDARD-LENGTH-TYPE" ENCODING="UTF-8"`,
        `<ho:BIT-LENGTH>8</ho:BIT-LENGTH>`);
    assert(decoded(input("s", "/T/Fixed", 0), types, cast(const(ubyte)[]) "ab\0", character) == "{s: ?} + 616200",
        "the bits of a coding no longer than a character are not the string's length");
}

@("appendSomeipValues: an empty dynamic array of empty structures is [], the parameters after it read")
unittest
{
    const types = numbers ~ complexType("/T/Empty", "Empty", "STRUCTURE", "");
    const inputs = input("e", "/T/Empty", 0, array(0, 10)) ~ input("x", "/CommonDatatype_UINT8", 1);
    assert(decoded(inputs, types, bytes(0, 0, 0, 0, 7)) == "{e: [], x: 7}");
}

@("appendSomeipValues: a fixed array of two dimensions told a length field: one before each")
unittest
{
    const inputs = input("m", "/CommonDatatype_UINT8", 0, `<fx:ARRAY-DECLARATION>` ~ dimension(1, 2, 2)
            ~ dimension(2, 2, 2) ~ `</fx:ARRAY-DECLARATION>` ~ utilization(arrayLengthField: 8));
    assert(decoded(inputs, numbers, bytes(6, 2, 1, 2, 2, 3, 4)) == "{m: [[1, 2], [3, 4]]}");
}
