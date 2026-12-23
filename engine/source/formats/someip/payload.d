//! The payload of a SOME/IP message decoded by the description of its method
//! (formats/someip/services): its parameters as `{Name: value, Struct: {A: 1}, Array: [1, 2]}`,
//! an enumeration as `ON (1)`, a string in quotes. Which parameters a message carries is its
//! type's: the input ones of a request or a notification, the return ones of a response E_OK;
//! an error, a response of another code and a segment of SOME/IP-TP are not decoded. What can't
//! be decoded (a value that doesn't fit, an unsupported type, the limits reached) is `?`, the
//! bytes from there on after `+` in hex, as are the bytes no parameter takes. A tagged structure
//! and tagged parameters (tag, length, value) show their members in the order sent, one of an
//! unknown Data ID as `0x012: <hex>`, one sent again marked `(repeated)`, then each mandatory one
//! not sent as `name: (missing)`; a member that can't be read is `?` and the next one is read,
//! a broken tag stops (and nothing is marked missing).
//! The length and type fields are big-endian whatever the order of the values (PRS_SOMEIP_00759).
//! After a value of variable length its description may ask for padding: a next value that isn't aligned without it
//! is `?`, as no log was seen yet that tells which bytes senders skip. Allocates nothing;
//! a payload built to hang it is cut by a depth and a count of values, and reading stops once
//! the line is full (`full` of the builder): a record of thousands of messages costs no more.
module formats.someip.payload;

import formats.someip.services;
import utils.short_line : ShortLine;
import utils.utf : ByteOrder, Utf16Bytes, writeUtf8;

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
    // Tagged parameters take the payload to its end, their length fields of wire type 4 of 4 bytes
    const tagged = values.length && values[0].dataId != SomeipValue.noDataId;
    const ok = tagged ? decoder.tagged(values, data, true, 0, 4, true) : decoder.members(values, data, true, 0, true);
    const rest = ok ? data : payload[decoder.stoppedAt .. $];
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
    size_t alignment; // the one the value before asks of the next (SomeipValue.alignment), 0 for none; taken by takeAlignment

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
        if (!takeAlignment(data))
            return failed(data, separated);
        const hasLength = dimension < v.dimensions.length ? v.dimensions[dimension].lengthField != 0 : v.lengthField != 0;
        scope (exit)
        {
            if (hasLength)
                alignment = 0; // its length tells where it ends, whatever is inside
            // Asked of the whole value, not of each element of an array
            if (dimension == 0 && v.alignment > 1 && isVariable(v))
                alignment = v.alignment;
        }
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
            if (!lengthed(v.lengthField, data, inner))
                return failed(data, separated);
            // A tagged one has a length field (formats/someip/services_drafts), of the size of
            // its members' of wire type 4
            if (t.tagged)
                return tagged(t.members, inner, own, depth + 1, v.lengthField, separated);
            return members(t.members, inner, own, depth + 1, separated);
        case SomeipTypeKind.union_:
            return union_(*t, v, data, own, depth, separated);
        case SomeipTypeKind.typedef_:
            return value(t.members[0], data, own, depth + 1, 0, separated);
        }
    }

    // Forgets the alignment the value before asked. @returns whether the next one, at `data`, has it with no padding
    bool takeAlignment(const(ubyte)[] data) nothrow @nogc
    {
        const wanted = alignment;
        alignment = 0;
        // From the start of the message, its header of 16 bytes counted
        return wanted == 0 || (data.ptr - whole.ptr + 16) % wanted == 0;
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
        if (!d.lengthField)
            return elements(v, data, big, depth, dimension, separated);
        const(ubyte)[] inner;
        if (!lengthed(d.lengthField, data, inner))
            return failed(data, separated);
        return elements(v, inner, big, depth, dimension, separated);
    }

    // `[element, ...]` of dimension `dimension` from `bytes`: a fixed count (of bytes of a
    // length, those past them skipped), else every element in them
    bool elements(ref const SomeipValue v, ref const(ubyte)[] bytes, bool big, size_t depth,
        size_t dimension, bool separated) nothrow @nogc
    {
        builder.appendAscii("[", separated);
        bool ok = true;
        if (v.dimensions[dimension].fixed)
        {
            foreach (i; 0 .. v.dimensions[dimension].maximum)
            {
                if (i)
                    builder.appendAscii(",", false);
                if (!value(v, bytes, big, depth + 1, dimension + 1, i != 0))
                {
                    ok = false;
                    break;
                }
            }
        }
        else
        {
            // Every element takes bytes (formats/someip/services): the loop ends
            for (size_t i; bytes.length && ok; i++)
            {
                if (i)
                    builder.appendAscii(",", false);
                ok = value(v, bytes, big, depth + 1, dimension + 1, i != 0);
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
        if (!unsignedOf(v.lengthField, after, true, length) || !unsignedOf(v.typeField, after, true, selector))
            return failed(data, separated);
        const(ubyte)[] inner = after;
        if (v.lengthField)
        {
            if (length > after.length)
                return failed(data, separated);
            inner = after[0 .. cast(size_t) length];
            after = after[cast(size_t) length .. $];
        }
        if (selector != 0 && selector <= t.members.length || v.lengthField)
        {
            const ok = unionMember(t, selector, inner, big, depth, separated);
            data = v.lengthField ? after : inner;
            return ok;
        }
        if (selector != 0)
            return failed(data, separated);
        builder.appendAscii("(type 0)", separated);
        data = after;
        return true;
    }

    // The member of number `selector` of union `t` from `bytes`: `{member: value}`, `(type 9)`
    // for none (its bytes skipped)
    bool unionMember(ref const SomeipType t, ulong selector, ref const(ubyte)[] bytes, bool big,
        size_t depth, bool separated) nothrow @nogc
    {
        if (selector == 0 || selector > t.members.length)
        {
            ShortLine type;
            type.put("(type ").dec(selector).put(")");
            builder.appendAscii(type.text, separated);
            return true;
        }
        const member = &t.members[cast(size_t) selector - 1];
        builder.appendAscii("{", separated);
        builder.appendUtf8(member.name, false);
        builder.appendAscii(":", false);
        const ok = value(*member, bytes, big, depth + 1, 0, true);
        builder.appendAscii("}", false);
        return ok;
    }

    // The members of a tagged structure, or tagged parameters, from all of `data`: each of a
    // tag (its wire type, its Data ID), its length, its value; `{name: value, 0x012: <hex>}` in
    // the order sent, a member sent again marked `(repeated)`, then each mandatory one not sent
    // `name: (missing)` (by Data ID). A member that can't be read is `?` and the next one read; a
    // broken tag, the limits reached stop: false, no member marked missing. `container` is the
    // size of the length fields of wire type 4
    bool tagged(const(SomeipValue)[] members, ref const(ubyte)[] data, bool big, size_t depth,
        size_t container, bool separated) nothrow @nogc
    {
        // The Data IDs seen; members are by Data ID: the words up to the last one's cleared only
        DataIds seen = void;
        if (members.length)
            seen[0 .. members[$ - 1].dataId / 64 + 1] = 0;
        builder.appendAscii("{", separated);
        bool ok = true;
        bool first = true;
        for (; data.length; first = false)
        {
            if (!first)
                builder.appendAscii(",", false);
            // A known member counts in `delimited` (`basic` here), an unknown one here
            if (builder.full || values >= maxSomeipValues || depth > maxSomeipDepth)
            {
                ok = failed(data, !first);
                break;
            }
            alignment = 0; // its tag tells where it is
            const start = data;
            const(ubyte)[] content;
            if (!tagOf(data, container, content))
            {
                data = start;
                ok = failed(data, !first);
                break;
            }
            const wire = start[0] >> 4 & 7;
            const id = cast(ushort)((start[0] & 0xF) << 8 | start[1]);
            const m = memberOf(members, id);
            if (m is null || wire < 4)
                values++;
            if (m is null)
            {
                ShortLine name;
                name.hex(id, 3).put(":");
                builder.appendAscii(name.text, !first);
                if (content.length)
                    builder.appendHex(cast(const(char)[]) content);
                continue;
            }
            const repeated = isSeen(seen, id);
            seen[id / 64] |= 1UL << (id % 64);
            builder.appendUtf8(m.name, !first);
            builder.appendAscii(":", false);
            const read = wire < 4 ? basic(*m, content, big) : delimited(*m, content, big, depth, container, true);
            // Only the limits stop: any other member is read past one that can't be
            if (!read && (builder.full || values > maxSomeipValues))
            {
                ok = false;
                break;
            }
            if (repeated)
                builder.appendAscii("(repeated)");
        }
        if (ok)
            ok = missing(members, seen, data, first);
        builder.appendAscii("}", false);
        return ok;
    }

    // `name: (missing)` of each mandatory one of `members` whose Data ID isn't `seen` (of two of
    // one Data ID the first only: the second is never read), after the members sent (`first`:
    // none); each counts against the limit of values: false once it is reached
    bool missing(const(SomeipValue)[] members, ref const DataIds seen, const(ubyte)[] data, bool first) nothrow @nogc
    {
        foreach (i, ref m; members)
        {
            if (m.optional || i && members[i - 1].dataId == m.dataId || isSeen(seen, m.dataId))
                continue;
            if (!first)
                builder.appendAscii(",", false);
            if (builder.full || ++values > maxSomeipValues)
                return failed(data, !first);
            builder.appendUtf8(m.name, !first);
            builder.appendAscii(": (missing)", false);
            first = false;
        }
        return true;
    }

    // Takes a tag and its value's bytes from `data`: of a size of wire type 0 to 3, of a length
    // field of the size `container` (4), of 1, 2, 4 bytes (5 to 7); false if they don't fit
    static bool tagOf(ref const(ubyte)[] data, size_t container, out const(ubyte)[] content) nothrow @nogc
    {
        if (data.length < 2)
            return false;
        const wire = data[0] >> 4 & 7;
        data = data[2 .. $];
        if (wire < 4)
        {
            const size = size_t(1) << wire;
            if (size > data.length)
                return false;
            content = data[0 .. size];
            data = data[size .. $];
            return true;
        }
        const size = wire == 4 ? container : size_t(1) << (wire - 5);
        ulong length;
        if (!size || !unsignedOf(size, data, true, length) || length > data.length)
            return false;
        content = data[0 .. cast(size_t) length];
        data = data[cast(size_t) length .. $];
        return true;
    }

    // A tagged member of wire type 0 to 3: a number of the size of `bytes` (through typedefs)
    bool basic(ref const SomeipValue v, const(ubyte)[] bytes, bool big) nothrow @nogc
    {
        const(SomeipValue)* at = &v;
        bool own = at.order == SomeipOrder.inherited ? big : at.order == SomeipOrder.big;
        for (size_t hops; hops < maxSomeipDepth && at.type < types.length && !at.dimensions.length
                && types[at.type].kind == SomeipTypeKind.typedef_; hops++)
        {
            at = &types[at.type].members[0];
            own = at.order == SomeipOrder.inherited ? own : at.order == SomeipOrder.big;
        }
        if (at.dimensions.length || at.type >= types.length)
            return failed(bytes, true);
        const t = &types[at.type];
        switch (t.kind)
        {
        case SomeipTypeKind.boolean, SomeipTypeKind.unsigned, SomeipTypeKind.signed,
                SomeipTypeKind.floating, SomeipTypeKind.enumeration:
            if (t.size == bytes.length)
                return number(*t, bytes, own, true);
            return failed(bytes, true);
        default:
            return failed(bytes, true);
        }
    }

    // The value `v` of all of `bytes`, of a length told before them (a tag's): an array's
    // elements, a string, a structure's members (tagged: of length fields of wire type 4 of
    // `container` bytes), a union's type and member; the bytes past it skipped
    bool delimited(ref const SomeipValue v, const(ubyte)[] bytes, bool big, size_t depth,
        size_t container, bool separated) nothrow @nogc
    {
        if (builder.full || ++values > maxSomeipValues || depth > maxSomeipDepth)
            return failed(bytes, separated);
        const own = v.order == SomeipOrder.inherited ? big : v.order == SomeipOrder.big;
        if (v.dimensions.length)
            return elements(v, bytes, own, depth, 0, separated);
        if (v.type >= types.length)
            return failed(bytes, separated);
        const t = &types[v.type];
        final switch (t.kind)
        {
        case SomeipTypeKind.unsupported:
            return failed(bytes, separated);
        case SomeipTypeKind.boolean, SomeipTypeKind.unsigned, SomeipTypeKind.signed,
                SomeipTypeKind.floating, SomeipTypeKind.enumeration:
            return number(*t, bytes, own, separated);
        case SomeipTypeKind.text:
            return quoted(*t, v, bytes, own, separated) || failed(bytes, separated);
        case SomeipTypeKind.structure:
            if (t.tagged)
                return tagged(t.members, bytes, own, depth + 1, container, separated);
            return members(t.members, bytes, own, depth + 1, separated);
        case SomeipTypeKind.union_:
            // Its length covers its type field (SOME/IP)
            ulong selector;
            if (!unsignedOf(v.typeField, bytes, true, selector))
                return failed(bytes, separated);
            return unionMember(*t, selector, bytes, own, depth, separated);
        case SomeipTypeKind.typedef_:
            return delimited(t.members[0], bytes, own, depth + 1, container, separated);
        }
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
            if (!lengthed(v.lengthField, data, bytes))
                return failed(data, separated);
        }
        else if (t.fixedLength && v.length && v.length <= data.length)
        {
            bytes = data[0 .. v.length];
            data = data[v.length .. $];
        }
        else
            return failed(data, separated);
        if (quoted(t, v, bytes, big, separated))
            return true;
        data = start;
        return failed(data, separated);
    }

    // The string of `bytes` in quotes, up to its first zero; false (nothing appended) if it is
    // fixed and longer than its length: malformed, a shorter one taken (SOME/IP)
    bool quoted(ref const SomeipType t, ref const SomeipValue v, const(ubyte)[] bytes, bool big, bool separated) nothrow @nogc
    {
        if (t.fixedLength && v.length && bytes.length > v.length)
            return false;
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
            appendUtf16(bytes, big ? ByteOrder.big : ByteOrder.little);
        builder.appendAscii(`"`, false);
        return true;
    }

    // UTF-16 of `order` unless its byte order mark tells, up to its first zero, as UTF-8 (utils/utf:
    // a lone surrogate and an odd last byte U+FFFD)
    void appendUtf16(const(ubyte)[] bytes, ByteOrder order) nothrow @nogc
    {
        if (bytes.length >= 2 && (bytes[0] == 0xFE && bytes[1] == 0xFF || bytes[0] == 0xFF && bytes[1] == 0xFE))
        {
            order = bytes[0] == 0xFE ? ByteOrder.big : ByteOrder.little;
            bytes = bytes[2 .. $];
        }
        for (size_t at; at + 1 < bytes.length; at += 2)
            if (bytes[at] == 0 && bytes[at + 1] == 0)
            {
                bytes = bytes[0 .. at];
                break;
            }
        if (order == ByteOrder.big)
            appendUtf16As!(ByteOrder.big)(bytes);
        else
            appendUtf16As!(ByteOrder.little)(bytes);
    }

    // `bytes` of UTF-16 in `order` as UTF-8, a chunk at a time
    private void appendUtf16As(ByteOrder order)(const(ubyte)[] bytes) nothrow @nogc
    {
        import std.algorithm.comparison : min;

        char[256] chunk;
        while (bytes.length != 0)
        {
            const written = writeUtf8(Utf16Bytes!order(bytes), chunk[]); // 4 bytes at least: never stuck
            builder.appendUtf8(chunk[0 .. written.written], false);
            // Units read to bytes: an odd last byte counts as a unit of its own, hence min
            bytes = bytes[min(2 * written.read, bytes.length) .. $];
        }
    }

    // The bytes a length field of `size` bytes before them tells, taken from `data`
    bool lengthed(size_t size, ref const(ubyte)[] data, out const(ubyte)[] inner) nothrow @nogc
    {
        const start = data;
        ulong length;
        if (!unsignedOf(size, data, true, length) || length > data.length)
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

// Whether how many bytes `v` takes differs from message to message: only such a value is padded (SOME/IP)
bool isVariable(ref const SomeipValue v) pure nothrow @nogc @safe
{
    foreach (ref d; v.dimensions)
        if (!d.fixed)
            return true;
    return v.lengthField != 0;
}

// A set of Data IDs (of 12 bits), a bit each
alias DataIds = ulong[(SomeipValue.maxDataId + 1) / 64];

bool isSeen(ref const DataIds seen, ushort id) pure nothrow @nogc @safe
{
    return (seen[id / 64] & 1UL << (id % 64)) != 0;
}

// The first of `members` (by their Data ID: a binary search) of Data ID `id`, null if none
const(SomeipValue)* memberOf(const(SomeipValue)[] members, ushort id) pure nothrow @nogc @safe
{
    size_t low, high = members.length;
    while (low < high)
    {
        const middle = (low + high) / 2;
        if (members[middle].dataId < id)
            low = middle + 1;
        else
            high = middle;
    }
    return low < members.length && members[low].dataId == id ? &members[low] : null;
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
    import utils.fixed_decimal : withPoint;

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
        line.put(withPoint(text[0 .. written]));
    else
        line.put("?");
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

@("appendSomeipValues: a UTF-16 string by the rule of utils/utf: a lone surrogate and an odd last byte U+FFFD")
unittest
{
    const types = commonType("/T/Utf16", "STRINGUTF16DYNAMIC", "/C/Utf16");
    const codings = stringCoding("/C/Utf16", "UTF-16", "LEADING-LENGTH-INFO-TYPE", "EXPLICIT", "ZERO");
    const inputs = input("lone", "/T/Utf16", 0, utilization(lengthField: 8))
        ~ input("odd", "/T/Utf16", 1, utilization(lengthField: 8));
    const payload = bytes(6, 0xFE, 0xFF, 0xD8, 0x3D, 0, 'x') ~ bytes(3, 0, 'y', 'z');
    assert(decoded(inputs, types, payload, codings) == "{lone: \"\uFFFDx\", odd: \"y\uFFFD\"}");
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

@("appendSomeipValues: bit fields as their whole unsigned type (SOME/IP), more bits than the type ?")
unittest
{
    const types = numbers ~ commonType("/T/Bits12", "Bits12", "/C/Bits12")
        ~ enumType("/T/Mode", "Mode", "/C/Bits12", "2748", "ABC");
    const codings = coding("/C/Bits12", "Bits12", "A_UINT16", "", `<ho:BIT-LENGTH>12</ho:BIT-LENGTH>`);
    const inputs = input("u", "/CommonDatatype_UINT16", 0, utilization(bitLength: 12)) ~ input("c", "/T/Bits12", 1)
        ~ input("e", "/T/Mode", 2) ~ input("wide", "/CommonDatatype_UINT16", 3, utilization(bitLength: 20));
    assert(decoded(inputs, types, bytes(0x0F, 0xFF, 0x0A, 0xBC, 0x0A, 0xBC, 1, 2), codings)
        == "{u: 4095, c: 2748, e: ABC (2748), wide: ?} + 0102");
}

version (unittest)
{
    // A tagged structure S of a: UINT8 (1), b: UINT16 (2), s: a string (3), arr: UINT8[] (4),
    // none of them mandatory
    enum tlvTypes = numbers ~ commonType("/T/Utf8", "STRINGUTF8DYNAMIC", "/C/Utf8")
        ~ complexType("/T/S", "S", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0, dataId(1) ~ notMandatory)
            ~ member("b", "/CommonDatatype_UINT16", 1, dataId(2) ~ notMandatory)
            ~ member("s", "/T/Utf8", 2, dataId(3) ~ notMandatory)
            ~ member("arr", "/CommonDatatype_UINT8", 3, array(0, 10) ~ dataId(4) ~ notMandatory));
    enum tlvCodings = stringCoding("/C/Utf8", "UTF-8", "LEADING-LENGTH-INFO-TYPE", "EXPLICIT", "ZERO");
}

@("appendSomeipValues: a tagged structure: members by their tags in the order sent, an unknown one in hex")
unittest
{
    // b (wire 1), a (wire 0), Data ID 9 unknown (wire 0), s (wire 5: a length field of 1 byte)
    const inner = bytes(0x10, 2, 0, 5) ~ bytes(0x00, 1, 7) ~ bytes(0x00, 9, 0xAA)
        ~ bytes(0x50, 3, 4, 0xEF, 0xBB, 0xBF, 'x');
    const text = decoded(input("p", "/T/S", 0), tlvTypes, bytes(0, 0, 0, cast(int) inner.length) ~ inner, tlvCodings);
    assert(text == `{p: {b: 5, a: 7, 0x009: AA, s: "x"}}`, text);
}

@("appendSomeipValues: wire type 4 is of the length field of the tagged structure, an unknown member's too")
unittest
{
    const inner = bytes(0x40, 4, 2, 1, 2) ~ bytes(0x40, 7, 1, 0xFF);
    const text = decoded(input("p", "/T/S", 0, utilization(lengthField: 8)), tlvTypes,
        bytes(cast(int) inner.length) ~ inner, tlvCodings);
    assert(text == "{p: {arr: [1, 2], 0x007: FF}}", text);
}

@("appendSomeipValues: in a tagged structure a union's length covers its type, a fixed string has a length field")
unittest
{
    const types = numbers ~ complexType("/T/U", "U", "UNION", member("small", "/CommonDatatype_UINT8", 0)
            ~ member("big", "/CommonDatatype_UINT32", 1))
        ~ commonType("/T/Fixed", "Name", "/C/Fixed")
        ~ complexType("/T/S", "S", "STRUCTURE", member("u", "/T/U", 0, dataId(1)) ~ member("f", "/T/Fixed", 1, dataId(2)));
    const codings = coding("/C/Fixed", "Name", "A_UNICODE2STRING", `CATEGORY="STANDARD-LENGTH-TYPE" ENCODING="UTF-8"`,
        `<ho:BIT-LENGTH>40</ho:BIT-LENGTH>`);
    const inner = bytes(0x60, 1, 0, 8, 0, 0, 0, 2, 0, 0, 1, 0) ~ bytes(0x50, 2, 3, 'a', 'b', 0);
    assert(decoded(input("p", "/T/S", 0), types, bytes(0, 0, 0, cast(int) inner.length) ~ inner, codings)
        == `{p: {u: {big: 256}, f: "ab"}}`);
}

@("appendSomeipValues: a tagged member that can't be read is ?, the next one read; a broken tag stops")
unittest
{
    // a: UINT8 sent as wire 1 (2 bytes), then b
    const inner = bytes(0x10, 1, 0, 9) ~ bytes(0x10, 2, 0, 7);
    assert(decoded(input("p", "/T/S", 0), tlvTypes, bytes(0, 0, 0, cast(int) inner.length) ~ inner, tlvCodings)
        == "{p: {a: ?, b: 7}}");
    // A tag whose data is past the structure's length
    assert(decoded(input("p", "/T/S", 0), tlvTypes, bytes(0, 0, 0, 3, 0x10, 2, 0), tlvCodings)
        == "{p: {?}} + 100200");
}

@("appendSomeipValues: tagged parameters of a method: tags from the start of the payload, to its end")
unittest
{
    const inputs = input("x", "/CommonDatatype_UINT8", 0, dataId(1)) ~ input("y", "/CommonDatatype_UINT16", 1, dataId(2));
    assert(decoded(inputs, numbers, bytes(0x10, 2, 0, 3, 0x00, 1, 4)) == "{y: 3, x: 4}");
}

@("appendSomeipValues: a field of a Data ID is one tagged parameter")
unittest
{
    const services = servicesOf(serviceInterface("S", 1, 1, fields(field("V", "/CommonDatatype_UINT8", 10, -1, -1,
            dataId(1)))), numbers);
    assert(textOf(services, services.find(1, 1, 10).output, bytes(0x00, 1, 5)) == "{V: 5}");
}

@("appendSomeipValues: unknown tags count against the limit of values")
unittest
{
    import std.algorithm : canFind;

    ubyte[] payload;
    foreach (i; 0 .. maxSomeipValues + 10)
        payload ~= bytes(0x00, 0x0F, 0xFF, 1);
    const text = decoded(input("x", "/CommonDatatype_UINT8", 0, dataId(1)), numbers, payload);
    assert(text.canFind("?") && text.canFind(" + "), text[$ - 40 .. $]);
}

@("appendSomeipValues: a field of MANDATORY false in an accessor still decoded")
unittest
{
    const services = servicesOf(serviceInterface("S", 1, 1, fields(field("V", "/CommonDatatype_UINT8", 10, -1, -1,
            `<service:GETTER><fx:MANDATORY>false</fx:MANDATORY></service:GETTER>`))), numbers);
    assert(textOf(services, services.find(1, 1, 10).output, bytes(5)) == "{V: 5}");
}

@("appendSomeipValues: a float of fewer bits than its size is ?, not a bit field")
unittest
{
    const types = numbers ~ commonType("/T/Half", "Half", "/C/Half");
    const codings = coding("/C/Half", "Half", "A_FLOAT64", "", `<ho:BIT-LENGTH>32</ho:BIT-LENGTH>`);
    const inputs = input("f", "/T/Half", 0);
    // Eight bytes: a float64 read whole would take them
    const payload = bytes(0x3F, 0x80, 0, 0, 0x3F, 0x80, 0, 0);
    const coded = decoded(inputs, types, payload, codings);
    assert(coded == "{f: ?} + 3F800000 3F800000", coded);
    const told = decoded(input("g", "/CommonDatatype_FLOAT64", 0, utilization(bitLength: 32)), numbers, payload);
    assert(told == "{g: ?} + 3F800000 3F800000", told);
}

@("appendSomeipValues: in a tagged structure a member's length is its tag's, its own told 0 too")
unittest
{
    const types = numbers ~ complexType("/T/In", "In", "STRUCTURE", member("x", "/CommonDatatype_UINT8", 0, dataId(1)))
        ~ complexType("/T/S", "S", "STRUCTURE",
            member("arr", "/CommonDatatype_UINT8", 0, array(0, 10) ~ utilization(arrayLengthField: 0) ~ dataId(4))
            ~ member("in", "/T/In", 1, utilization(lengthField: 0) ~ dataId(5)));
    const inner = bytes(0x50, 4, 2, 1, 2) ~ bytes(0x50, 5, 3, 0x00, 1, 9);
    const text = decoded(input("p", "/T/S", 0), types, bytes(0, 0, 0, cast(int) inner.length) ~ inner);
    assert(text == "{p: {arr: [1, 2], in: {x: 9}}}", text);
}

@("appendSomeipValues: a tagged member counts once against the limit of values")
unittest
{
    import std.algorithm : canFind;

    // Empty arrays of their own Data IDs: one value each, under the limit, counted twice over it
    string inputs;
    ubyte[] payload;
    foreach (int i; 0 .. cast(int) maxSomeipValues * 3 / 4)
    {
        inputs ~= input("a" ~ i.to!string, "/CommonDatatype_UINT8", i, array(0, 10) ~ dataId(i));
        payload ~= bytes(0x50 | i >> 8, i & 0xFF, 0);
    }
    const text = decoded(inputs, numbers, payload);
    assert(!text.canFind("?"), text[$ - 40 .. $]);
}

@("appendSomeipValues: a nested tagged structure takes the size of wire type 4 of the outer one")
unittest
{
    const types = numbers ~ complexType("/T/In", "In", "STRUCTURE",
            member("arr", "/CommonDatatype_UINT8", 0, array(0, 10) ~ dataId(1)))
        ~ complexType("/T/S", "S", "STRUCTURE", member("in", "/T/In", 0, dataId(2)));
    // The outer length field of 1 byte: wire 4 of 1 byte, the inner structure's own 32 bits not used
    const inner = bytes(0x40, 2, 4, 0x40, 1, 1, 7);
    const text = decoded(input("p", "/T/S", 0, utilization(lengthField: 8)), types, bytes(cast(int) inner.length) ~ inner);
    assert(text == "{p: {in: {arr: [7]}}}", text);
}

@("appendSomeipValues: a tagged union of an unknown type, a number through a typedef, the first of two Data IDs")
unittest
{
    const types = numbers ~ complexType("/T/U", "U", "UNION", member("small", "/CommonDatatype_UINT8", 0))
        ~ complexType("/T/Alias", "Alias", "TYPEDEF", member("v", "/CommonDatatype_UINT16", 0))
        ~ complexType("/T/S", "S", "STRUCTURE", member("u", "/T/U", 0, dataId(1))
            ~ member("t", "/T/Alias", 1, dataId(2)) ~ member("first", "/CommonDatatype_UINT8", 2, dataId(3))
            ~ member("second", "/CommonDatatype_UINT8", 3, dataId(3)));
    const inner = bytes(0x50, 1, 5, 0, 0, 0, 9, 0xAA) ~ bytes(0x10, 2, 1, 2) ~ bytes(0x00, 3, 4);
    const text = decoded(input("p", "/T/S", 0), types, bytes(0, 0, 0, cast(int) inner.length) ~ inner);
    assert(text == "{p: {u: (type 9), t: 258, first: 4}}", text);
}

@("appendSomeipValues: an array of a typedef of a Data ID, a member not mandatory with none: by position")
unittest
{
    const types = numbers ~ complexType("/T/Alias", "Alias", "TYPEDEF", member("v", "/CommonDatatype_UINT8", 0, dataId(3)))
        ~ complexType("/T/S", "S", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 0, notMandatory)
            ~ member("b", "/T/Alias", 1));
    const inputs = input("arr", "/T/Alias", 0, array(0, 10)) ~ input("p", "/T/S", 1);
    const text = decoded(inputs, types, bytes(0, 0, 0, 2, 1, 2, 5, 6));
    assert(text == "{arr: [1, 2], p: {a: 5, b: 6}}", text);
}

version (unittest)
{
    // A tagged structure R of a: UINT8 (1), b: UINT8 (2, not mandatory), c: UINT8 (3)
    enum requiredTypes = numbers ~ complexType("/T/R", "R", "STRUCTURE",
            member("c", "/CommonDatatype_UINT8", 0, dataId(3))
            ~ member("b", "/CommonDatatype_UINT8", 1, dataId(2) ~ notMandatory)
            ~ member("a", "/CommonDatatype_UINT8", 2, dataId(1)));
}

@("appendSomeipValues: a mandatory tagged member not sent is (missing), after those sent, by Data ID")
unittest
{
    const inner = bytes(0x00, 2, 5);
    const text = decoded(input("p", "/T/R", 0), requiredTypes, bytes(0, 0, 0, cast(int) inner.length) ~ inner);
    assert(text == "{p: {b: 5, a: (missing), c: (missing)}}", text);
    const empty = decoded(input("p", "/T/R", 0), requiredTypes, bytes(0, 0, 0, 0));
    assert(empty == "{p: {a: (missing), c: (missing)}}", empty);
}

@("appendSomeipValues: a tagged member sent again is (repeated), a mandatory one and not")
unittest
{
    const inner = bytes(0x00, 1, 1) ~ bytes(0x00, 2, 2) ~ bytes(0x00, 2, 3) ~ bytes(0x00, 1, 4) ~ bytes(0x00, 3, 5);
    const text = decoded(input("p", "/T/R", 0), requiredTypes, bytes(0, 0, 0, cast(int) inner.length) ~ inner);
    assert(text == "{p: {a: 1, b: 2, b: 3 (repeated), a: 4 (repeated), c: 5}}", text);
    // One that can't be read is still there
    const bad = bytes(0x10, 1, 0, 1) ~ bytes(0x00, 1, 2) ~ bytes(0x00, 3, 5);
    const twice = decoded(input("p", "/T/R", 0), requiredTypes, bytes(0, 0, 0, cast(int) bad.length) ~ bad);
    assert(twice == "{p: {a: ?, a: 2 (repeated), c: 5}}", twice);
}

@("appendSomeipValues: tagged parameters: a mandatory one not sent is (missing)")
unittest
{
    const inputs = input("x", "/CommonDatatype_UINT8", 0, dataId(1)) ~ input("y", "/CommonDatatype_UINT16", 1, dataId(2));
    assert(decoded(inputs, numbers, bytes(0x10, 2, 0, 3)) == "{y: 3, x: (missing)}");
}

@("appendSomeipValues: no member is (missing) where reading stopped: a broken tag")
unittest
{
    // a, then one byte of a tag
    const text = decoded(input("p", "/T/R", 0), requiredTypes, bytes(0, 0, 0, 4, 0x00, 1, 7, 0x00));
    assert(text == "{p: {a: 7, ?}} + 00", text);
}

@("appendSomeipValues: the second of two members of one Data ID is never (missing)")
unittest
{
    const types = numbers ~ complexType("/T/S", "S", "STRUCTURE", member("first", "/CommonDatatype_UINT8", 0, dataId(3))
            ~ member("second", "/CommonDatatype_UINT8", 1, dataId(3)));
    const inner = bytes(0x00, 3, 4);
    assert(decoded(input("p", "/T/S", 0), types, bytes(0, 0, 0, cast(int) inner.length) ~ inner) == "{p: {first: 4}}");
}

@("appendSomeipValues: (missing) marks count against the limit of values")
unittest
{
    import std.algorithm : canFind;

    // Short names: the limit is reached before the line is full
    string members;
    foreach (int i; 0 .. cast(int) maxSomeipValues - 1)
        members ~= member("m", "/CommonDatatype_UINT8", i, dataId(i + 1));
    // Two empty structures: 2 values and nearly twice the limit of marks
    const text = decoded(input("p", "/T/Many", 0) ~ input("q", "/T/Many", 1),
        numbers ~ complexType("/T/Many", "Many", "STRUCTURE", members), bytes(0, 0, 0, 0) ~ bytes(0, 0, 0, 0));
    assert(text.canFind("(missing)") && text.canFind("?"), text.length > 60 ? text[$ - 60 .. $] : text);
}

@("appendSomeipValues: length fields and the type of a union are big-endian, whatever the order of the values")
unittest
{
    enum little = false;
    // (PRS_SOMEIP_00759) an array, a string, a structure, a union
    assert(decoded(input("a", "/CommonDatatype_UINT16", 1, utilization(little) ~ array(0, 9)), numbers,
        bytes(0, 0, 0, 4, 1, 0, 2, 0)) == "{a: [1, 2]}");
    assert(decoded(input("s", "/T", 1, utilization(little, 16)), commonType("/T", "T", "/C"), bytes(0, 2, 'h', 'i'),
        stringCoding("/C", "UTF-8", "LEADING-LENGTH-INFO-TYPE")) == `{s: "hi"}`);
    assert(decoded(input("s", "/St", 1, utilization(little, 16)), numbers ~ complexType("/St", "St", "STRUCTURE",
        member("x", "/CommonDatatype_UINT16", 1)), bytes(0, 2, 7, 0)) == "{s: {x: 7}}");
    assert(decoded(input("u", "/U", 1, utilization(little, 16, -1, 16)), numbers ~ complexType("/U", "U", "UNION",
        member("x", "/CommonDatatype_UINT8", 1) ~ member("y", "/CommonDatatype_UINT16", 2)),
        bytes(0, 2, 0, 2, 7, 0)) == "{u: {y: 7}}");
    // In a tagged structure: the length of a member too
    assert(decoded(input("s", "/St", 1, utilization(little, 16)), numbers ~ complexType("/St", "St", "STRUCTURE",
        member("a", "/CommonDatatype_UINT16", 1, array(0, 9) ~ dataId(1))),
        bytes(0, 8, 0x60, 1, 0, 4, 1, 0, 2, 0)) == "{s: {a: [1, 2]}}");
}

@("appendSomeipValues: after a value of variable length that is padded the next one is ? unless it is aligned as it is")
unittest
{
    enum padded = `<fx:UTILIZATION><fx:SERIALIZATION-ATTRIBUTES><fx:ARRAY-LENGTH-FIELD-SIZE>8</fx:ARRAY-LENGTH-FIELD-SIZE>`
        ~ `<fx:BIT-ALIGNMENT>32</fx:BIT-ALIGNMENT></fx:SERIALIZATION-ATTRIBUTES></fx:UTILIZATION>`;
    enum inputs = input("a", "/CommonDatatype_UINT8", 1, padded ~ array(0, 9)) ~ input("n", "/CommonDatatype_UINT8", 2);
    assert(decoded(inputs, numbers, bytes(2, 1, 2, 0, 7)) == "{a: [1, 2], n: ?} + 0007");
    assert(decoded(inputs, numbers, bytes(3, 1, 2, 3, 7)) == "{a: [1, 2, 3], n: 7}", "at 4 bytes: nothing to skip");
    assert(decoded(input("a", "/CommonDatatype_UINT8", 1, padded ~ array(0, 9)), numbers, bytes(2, 1, 2)) == "{a: [1, 2]}",
        "the last one is not padded");
    // A fixed one is not padded (SOME/IP), nor are the elements inside
    assert(decoded(input("a", "/CommonDatatype_UINT8", 1, `<fx:UTILIZATION><fx:SERIALIZATION-ATTRIBUTES>`
        ~ `<fx:BIT-ALIGNMENT>32</fx:BIT-ALIGNMENT></fx:SERIALIZATION-ATTRIBUTES></fx:UTILIZATION>` ~ array(2, 2))
        ~ input("n", "/CommonDatatype_UINT8", 2), numbers, bytes(1, 2, 7)) == "{a: [1, 2], n: 7}");
    // The last of a structure, a value after the structure
    assert(decoded(input("s", "/St", 1) ~ input("n", "/CommonDatatype_UINT8", 2), numbers
        ~ complexType("/St", "St", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 1, padded ~ array(0, 9))),
        bytes(2, 1, 2, 0, 7)) == "{s: {a: [1, 2]}, n: ?} + 0007");
}

@("appendSomeipValues: a length field tells where its value ends: the padding asked inside it doesn't reach the next one")
unittest
{
    enum aligned = `<fx:BIT-ALIGNMENT>32</fx:BIT-ALIGNMENT>`;
    static string sizes(string fields)
    {
        return `<fx:UTILIZATION><fx:SERIALIZATION-ATTRIBUTES>` ~ fields ~ `</fx:SERIALIZATION-ATTRIBUTES></fx:UTILIZATION>`;
    }

    enum byLength = sizes(`<fx:LENGTH-FIELD-SIZE>8</fx:LENGTH-FIELD-SIZE>`);
    enum st = complexType("/St", "St", "STRUCTURE", member("a", "/CommonDatatype_UINT8", 1,
        sizes(`<fx:ARRAY-LENGTH-FIELD-SIZE>8</fx:ARRAY-LENGTH-FIELD-SIZE>` ~ aligned) ~ array(0, 9)));
    enum n = input("n", "/CommonDatatype_UINT8", 2);
    assert(decoded(input("s", "/St", 1, byLength) ~ n, numbers ~ st, bytes(2, 1, 5, 7)) == "{s: {a: [5]}, n: 7}");
    enum structures = sizes(`<fx:ARRAY-LENGTH-FIELD-SIZE>8</fx:ARRAY-LENGTH-FIELD-SIZE>`);
    assert(decoded(input("s", "/St", 1, structures ~ array(0, 9)) ~ n, numbers ~ st, bytes(2, 1, 5, 7))
        == "{s: [{a: [5]}], n: 7}", "of an array");

    // Its own padding is asked all the same
    assert(decoded(input("s", "/St", 1, sizes(`<fx:LENGTH-FIELD-SIZE>8</fx:LENGTH-FIELD-SIZE>` ~ aligned)) ~ n, numbers ~ st,
        bytes(2, 1, 5, 7)) == "{s: {a: [5]}, n: ?} + 07");
    // Of an array: once, after it, not between its elements
    enum pair = complexType("/In", "In", "STRUCTURE", member("b", "/CommonDatatype_UINT8", 1));
    enum both = sizes(`<fx:LENGTH-FIELD-SIZE>8</fx:LENGTH-FIELD-SIZE>` ~ aligned);
    assert(decoded(input("s", "/In", 1, both ~ array(2, 2)) ~ n, numbers ~ pair, bytes(1, 5, 1, 6, 7)) == "{s: [{b: 5}, {b: 6}], n: 7}");
    assert(decoded(input("s", "/In", 1, both ~ array(3, 3)) ~ n, numbers ~ pair, bytes(1, 5, 1, 6, 1, 7, 8))
        == "{s: [{b: 5}, {b: 6}, {b: 7}], n: ?} + 08");
}

@("appendSomeipValues: the point of a number is a point, whatever the locale of the process")
unittest
{
    import core.stdc.locale : LC_NUMERIC, setlocale;

    scope (exit)
        setlocale(LC_NUMERIC, "C");
    foreach (name; ["de_DE.UTF-8", "de-DE", "ru_RU.UTF-8"]) // those the system has
    {
        if (setlocale(LC_NUMERIC, name.ptr) is null)
            continue; // utils/fixed_decimal checks withPoint itself, with no locale
        assert(decoded(input("f", "/CommonDatatype_FLOAT32", 1) ~ input("d", "/CommonDatatype_FLOAT64", 2), numbers,
            bytes(0x3F, 0xC0, 0, 0, 0xC0, 0x04, 0, 0, 0, 0, 0, 0)) == "{f: 1.5, d: -2.5}", name);
    }
}
