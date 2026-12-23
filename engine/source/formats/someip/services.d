//! The descriptions of SOME/IP services, as their readers (formats/someip/services_fibex) give
//! them: the methods, events and accessors of fields of each service with their parameters, and
//! the types of those, referred to by their index. Checked once built: a type that contains
//! itself is not decoded, nor an array of values that may take no bytes (the payload would never
//! end it); the members of a tagged structure (TLV) and tagged parameters are sorted by their
//! Data ID, and tell whether they may be left out. Never changed once built: the threads of a
//! document's format look it up concurrently (formats/someip/payload).
module formats.someip.services;

//! What a type is
enum SomeipTypeKind : ubyte
{
    unsupported, //< of no known kind, or containing itself: not decoded
    boolean,
    unsigned,
    signed,
    floating,
    text, //< a string
    structure,
    union_,
    enumeration,
    typedef_, //< another name for the type of its one member
}

//! The encoding of a text
enum SomeipEncoding : ubyte
{
    utf8,
    utf16,
}

//! The byte order of a value
enum SomeipOrder : ubyte
{
    inherited, //< of the value it is in: big-endian at the top, as SOME/IP sends
    big,
    little,
}

//! A named value of an enumeration
struct SomeipEnumElement
{
    ulong value;
    string name;
}

//! A type of the values of a payload
struct SomeipType
{
    string name;
    SomeipTypeKind kind;
    ubyte size; //< in bytes of a number, of the value of an enumeration: 1, 2, 4 or 8
    bool signed; //< an enumeration of signed values: its elements' are sign-extended to 64 bits
    SomeipEncoding encoding; //< of a text
    bool terminated; //< a text ends with a zero
    bool byteOrderMark; //< a text starts with one
    bool fixedLength; //< a text of a fixed length (SomeipValue.length), perhaps after a length field
    bool tagged; //< a structure whose members are sent as tag, length, value (TLV): in any order,
    //< any of them left out; its members by their Data ID once built
    uint length; //< bytes of a text of fixed length its coding tells, 0 if it doesn't
    SomeipValue[] members; //< of a structure, a union (by position), a typedef (one)
    SomeipEnumElement[] elements; //< of an enumeration, by their value (as ulong) once built
}

//! A dimension of an array
struct SomeipDimension
{
    uint maximum; //< the count of a fixed array
    ubyte lengthField; //< bytes of the length (in bytes) before the array, 0 for none
    bool fixed; //< of `maximum` elements (after a length field: the bytes past them skipped); of
    //< neither a count nor a length field, its elements are not read
}

//! A parameter, a member of a structure or union, the value of a field
struct SomeipValue
{
    //! `type` of a value that can't be decoded
    enum uint noType = uint.max;
    //! `dataId` of a value sent without a tag
    enum ushort noDataId = ushort.max;
    //! The highest Data ID: of 12 bits
    enum ushort maxDataId = 0xFFF;

    string name;
    uint type = noType; //< its index in the types of the services
    SomeipOrder order;
    ubyte lengthField; //< bytes of the length before a text (a fixed one: if told), a structure, a union
    ubyte typeField; //< bytes of the type before the member of a union
    uint length; //< bytes of a text of fixed length, 0 if unknown
    ubyte alignment; //< bytes the value after this one begins at a multiple of, if this one is of variable length; 0, 1: at any
    ushort dataId = noDataId; //< of its tag (12 bits): a member of a tagged structure, a parameter
    //< of a method whose parameters are all tagged (sent as one tagged structure, by Data ID once
    //< built)
    bool optional; //< a tagged one that may be left out; a mandatory one left out is marked
    SomeipDimension[] dimensions; //< an array of them, the outermost first
}

//! A method, an event, or an accessor of a field: what its messages carry
struct SomeipMethod
{
    ushort service;
    ubyte major; //< of the interface version
    ushort id;
    string serviceName;
    string name;
    SomeipValue[] input; //< of a request, a notification
    SomeipValue[] output; //< of a response
}

//! The services read from one or more files of descriptions (SomeipServicesBuilder)
final class SomeipServices
{
    private SomeipType[] _types;
    private SomeipMethod[] _methods;
    private size_t[ulong] _byKey; // service, major version, method
    private size_t[uint] _byId; // service, method: the first of any version
    private string[] _duplicates;

    private this()
    {
    }

    //! How many methods, events and accessors it describes
    size_t length() const pure nothrow @nogc @safe
    {
        return _methods.length;
    }

    //! The types the values refer to by their index
    const(SomeipType)[] types() const pure nothrow @nogc @safe
    {
        return _types;
    }

    //! The methods left out because one of their service, version and ID came before
    //! ("Service.method"); the first one is kept
    const(string)[] duplicates() const pure nothrow @nogc @safe
    {
        return _duplicates;
    }

    //! @brief The method `method` of service `service` of major version `major`, else of any
    //! version
    //! @returns null if there is none
    const(SomeipMethod)* find(ushort service, ubyte major, ushort method) const nothrow @nogc @safe
    {
        if (auto at = keyOf(service, major, method) in _byKey)
            return &_methods[*at];
        if (auto at = (service << 16 | method) in _byId)
            return &_methods[*at];
        return null;
    }

    private static ulong keyOf(ushort service, ubyte major, ushort method) pure nothrow @nogc @safe
    {
        return cast(ulong) service << 24 | cast(ulong) major << 16 | method;
    }
}

//! Builds SomeipServices: the types first (their index is what values refer to), then the
//! methods; `finish` checks the types
struct SomeipServicesBuilder
{
    private SomeipType[] _types;
    private SomeipMethod[] _methods;

    //! @returns the index of `type`, by which values refer to it
    uint addType(SomeipType type) pure nothrow @safe
    {
        _types ~= type;
        return cast(uint)(_types.length - 1);
    }

    //! The type of index `index`, to fill in once the types it refers to have their index
    ref SomeipType type(uint index) pure nothrow @nogc @safe return
    {
        return _types[index];
    }

    //! How many types there are
    size_t typeCount() const pure nothrow @nogc @safe
    {
        return _types.length;
    }

    void addMethod(SomeipMethod method) pure nothrow @safe
    {
        _methods ~= method;
    }

    //! The services built, the builder emptied: a type that contains itself unsupported, an
    //! array of values that may take no bytes refers to no type
    immutable(SomeipServices) finish() @trusted
    {
        import std.algorithm : sort, SwapStrategy;

        auto services = new SomeipServices;
        services._types = _types;
        services._methods = _methods;
        _types = null;
        _methods = null;
        const order = markCycles(services._types);
        // By value, by Data ID, for a binary search; of one, the first of the file stays first
        foreach (ref t; services._types)
            if (t.kind == SomeipTypeKind.enumeration)
                sort!((a, b) => a.value < b.value, SwapStrategy.stable)(t.elements);
            else if (t.tagged)
                sortByDataId(t.members);
        foreach (ref m; services._methods)
        {
            sortByDataId(m.input);
            sortByDataId(m.output);
        }
        const sizes = minimumSizes(services._types, order);
        foreach (ref t; services._types)
            foreach (ref v; t.members)
                checkArray(v, services._types, sizes);
        foreach (i, ref m; services._methods)
        {
            foreach (ref v; m.input)
                checkArray(v, services._types, sizes);
            foreach (ref v; m.output)
                checkArray(v, services._types, sizes);
            const key = SomeipServices.keyOf(m.service, m.major, m.id);
            if (key in services._byKey)
            {
                services._duplicates ~= m.serviceName ~ "." ~ m.name;
                continue;
            }
            services._byKey[key] = i;
            services._byId.require(m.service << 16 | m.id, i);
        }
        return cast(immutable) services; // nothing else refers to it
    }
}

// Marks unsupported every type that contains itself, through its members or their arrays:
// the strongly connected components of the types (Tarjan's, with a stack of its own: a deep chain
// of types in a hostile file must not overflow the thread's, nor take quadratic time). Returns the
// types in an order where a type comes after those it contains (but for a cycle)
private size_t[] markCycles(SomeipType[] types) pure nothrow @safe
{
    enum size_t none = size_t.max;
    auto index = new size_t[types.length];
    auto low = new size_t[types.length];
    auto onStack = new bool[types.length];
    index[] = none;
    // Each type is pushed once on each: arrays of their full size, an explicit top (a slice cut
    // and appended to again would be copied whole on every push)
    auto stack = new size_t[types.length]; // of the types of the components not yet closed
    size_t stackTop;
    auto order = new size_t[types.length];
    size_t ordered;
    size_t counter;

    static struct Frame
    {
        size_t type;
        size_t member;
    }

    auto frames = new Frame[types.length];
    foreach (root; 0 .. types.length)
    {
        if (index[root] != none)
            continue;
        size_t depth = 1;
        frames[0] = Frame(root);
        index[root] = low[root] = counter++;
        stack[stackTop++] = root;
        onStack[root] = true;
        while (depth)
        {
            auto top = &frames[depth - 1];
            const v = top.type;
            const members = types[v].members;
            if (top.member < members.length)
            {
                const w = members[top.member++].type;
                if (w >= types.length)
                    continue;
                if (w == v)
                    types[v].kind = SomeipTypeKind.unsupported; // a member of its own type
                else if (index[w] == none)
                {
                    index[w] = low[w] = counter++;
                    stack[stackTop++] = w;
                    onStack[w] = true;
                    frames[depth++] = Frame(w);
                }
                else if (onStack[w] && index[w] < low[v])
                    low[v] = index[w];
                continue;
            }
            depth--;
            if (depth && low[v] < low[frames[depth - 1].type])
                low[frames[depth - 1].type] = low[v];
            if (low[v] != index[v])
                continue;
            // `v` closes a component: the types above it on the stack; of two or more, a cycle
            size_t start = stackTop - 1;
            while (stack[start] != v)
                start--;
            const cycle = stackTop - start > 1;
            foreach (t; stack[start .. stackTop])
            {
                onStack[t] = false;
                if (cycle)
                    types[t].kind = SomeipTypeKind.unsupported;
                order[ordered++] = t;
            }
            stackTop = start;
        }
    }
    return order;
}

// The fewest bytes a value of each type takes, without the arrays and length fields of the
// value that refers to it; `order` (markCycles) puts a type after those it contains, so each
// is taken once, with no recursion
private ulong[] minimumSizes(const(SomeipType)[] types, const(size_t)[] order) pure nothrow @safe
{
    auto sizes = new ulong[types.length];
    foreach (index; order)
    {
        const t = &types[index];
        ulong size;
        final switch (t.kind)
        {
        case SomeipTypeKind.unsupported, SomeipTypeKind.text:
            size = 1; // never 0: a text's own is its value's (lengthField, length)
            break;
        case SomeipTypeKind.boolean, SomeipTypeKind.unsigned, SomeipTypeKind.signed,
                SomeipTypeKind.floating, SomeipTypeKind.enumeration:
            size = t.size;
            break;
        case SomeipTypeKind.structure, SomeipTypeKind.typedef_:
            if (t.tagged)
                break; // any member left out
            foreach (ref m; t.members)
                size = saturated(size + valueSize(m, types, sizes));
            break;
        case SomeipTypeKind.union_:
            size = 0; // the length and type fields are the value's
            break;
        }
        sizes[index] = size;
    }
    return sizes;
}

// The fewest bytes `v` takes, its arrays and fields included, by the `sizes` of its type
private ulong valueSize(ref const SomeipValue v, const(SomeipType)[] types, const(ulong)[] sizes) pure nothrow @safe
{
    ulong size = elementSize(v, types, sizes);
    foreach_reverse (d; v.dimensions)
        size = d.lengthField ? d.lengthField : saturated(size * d.maximum);
    return size;
}

// The fewest bytes one element of `v` takes (`v` itself if it isn't an array)
private ulong elementSize(ref const SomeipValue v, const(SomeipType)[] types, const(ulong)[] sizes) pure nothrow @nogc @safe
{
    if (v.type >= types.length)
        return 1;
    const t = &types[v.type];
    if (t.kind == SomeipTypeKind.text)
        return t.fixedLength && !v.lengthField ? v.length : v.lengthField;
    if (t.kind == SomeipTypeKind.union_)
        return v.lengthField + v.typeField;
    if (t.kind == SomeipTypeKind.structure && v.lengthField)
        return v.lengthField;
    if (t.kind == SomeipTypeKind.unsupported)
        return 1;
    return sizes[v.type];
}

// Leaves `v` referring to no type if it is an array whose elements may take no bytes
private void checkArray(ref SomeipValue v, const(SomeipType)[] types, const(ulong)[] sizes) pure nothrow @safe
{
    if (!v.dimensions.length || v.type >= types.length)
        return;
    ulong element = elementSize(v, types, sizes);
    // Every dimension holds elements of the next one: none of them may take no bytes
    foreach_reverse (d; v.dimensions)
    {
        if (element == 0)
        {
            v.type = SomeipValue.noType;
            return;
        }
        element = d.lengthField ? d.lengthField : saturated(element * d.maximum);
    }
}

// Sorts tagged `values` (a tagged structure's members, tagged parameters) by Data ID
private void sortByDataId(SomeipValue[] values) pure @safe
{
    import std.algorithm : sort, SwapStrategy;

    if (values.length && values[0].dataId != SomeipValue.noDataId)
        sort!((a, b) => a.dataId < b.dataId, SwapStrategy.stable)(values);
}

private ulong saturated(ulong value) pure nothrow @nogc @safe
{
    return value > uint.max ? uint.max : value;
}

version (unittest)
{
    SomeipValue value(string name, uint type, const(SomeipDimension)[] dimensions...)
    {
        return SomeipValue(name, type, dimensions: dimensions.dup);
    }

    SomeipType number(string name, SomeipTypeKind kind, ubyte size)
    {
        return SomeipType(name, kind, size);
    }

    SomeipType structure(string name, SomeipValue[] members...)
    {
        return SomeipType(name, SomeipTypeKind.structure, members: members.dup);
    }
}

@("SomeipServices.find: by service, major version and method, else of any version")
unittest
{
    SomeipServicesBuilder b;
    b.addMethod(SomeipMethod(0x7B, 1, 0x8005, "Test", "TimeEvent"));
    b.addMethod(SomeipMethod(0x7B, 2, 0x8005, "Test", "TimeEventV2"));
    b.addMethod(SomeipMethod(0x7C, 1, 1, "Other", "get"));
    const services = b.finish();
    assert(services.length == 3);
    assert(services.find(0x7B, 1, 0x8005).name == "TimeEvent");
    assert(services.find(0x7B, 2, 0x8005).name == "TimeEventV2");
    assert(services.find(0x7B, 9, 0x8005).name == "TimeEvent", "the first of any version");
    assert(services.find(0x7C, 0, 1).name == "get");
    assert(services.find(0x7B, 1, 0x8006) is null);
    assert(services.find(0x7D, 1, 1) is null);
}

@("SomeipServicesBuilder.finish: a method of the service, version and ID of an earlier one is left out and named")
unittest
{
    SomeipServicesBuilder b;
    b.addMethod(SomeipMethod(1, 1, 2, "S", "first"));
    b.addMethod(SomeipMethod(1, 1, 2, "S", "second"));
    const services = b.finish();
    assert(services.find(1, 1, 2).name == "first");
    assert(services.duplicates == ["S.second"]);
}

@("SomeipServicesBuilder.finish: a type that contains itself, directly or through others, is unsupported")
unittest
{
    SomeipServicesBuilder b;
    const u8 = b.addType(number("UINT8", SomeipTypeKind.unsigned, 1));
    const self = b.addType(structure("Self"));
    b.type(self).members = [value("again", self)];
    const a = b.addType(structure("A"));
    const c = b.addType(structure("B"));
    b.type(a).members = [value("b", c, SomeipDimension(10, 4))];
    b.type(c).members = [value("a", a)];
    const outer = b.addType(structure("Outer", value("x", u8), value("a", a)));
    const services = b.finish();
    with (SomeipTypeKind)
    {
        assert(services.types[self].kind == unsupported);
        assert(services.types[a].kind == unsupported && services.types[c].kind == unsupported);
        assert(services.types[outer].kind == structure, "refers to a cycle, isn't in one");
        assert(services.types[u8].kind == unsigned);
    }
}

@("SomeipServicesBuilder.finish: an array of values that may take no bytes refers to no type")
unittest
{
    SomeipServicesBuilder b;
    const u8 = b.addType(number("UINT8", SomeipTypeKind.unsigned, 1));
    const empty = b.addType(structure("Empty"));
    const holder = b.addType(structure("Holder", value("e", empty)));
    const fixedNone = b.addType(structure("FixedNone", value("n", u8, SomeipDimension(0, 0, true))));
    b.addMethod(SomeipMethod(1, 1, 1, "S", "m", [
        value("empties", empty, SomeipDimension(1_000_000, 4)),
        value("holders", holder, SomeipDimension(4_000_000_000, 0, true)),
        value("ofFixedNone", fixedNone, SomeipDimension(10, 4)),
        value("bytes", u8, SomeipDimension(8, 4)),
        value("lengthed", empty, SomeipDimension(8, 4)),
        value("one", empty),
    ]));
    // A structure of a length field takes its bytes
    auto lengthed = &b._methods[0].input[4];
    lengthed.lengthField = 2;
    const m = b.finish().find(1, 1, 1);
    assert(m.input[0].type == SomeipValue.noType);
    assert(m.input[1].type == SomeipValue.noType, "a structure of a structure of nothing");
    assert(m.input[2].type == SomeipValue.noType, "a structure of an array of no elements");
    assert(m.input[3].type == u8);
    assert(m.input[4].type == empty, "its length field takes bytes");
    assert(m.input[5].type == empty, "not an array: shown as {}");
}

@("SomeipServicesBuilder.finish: a long chain of types is checked without deep recursion")
unittest
{
    SomeipServicesBuilder b;
    const u8 = b.addType(number("UINT8", SomeipTypeKind.unsigned, 1));
    uint last = u8;
    foreach (i; 0 .. 100_000)
        last = b.addType(structure("S", value("m", last)));
    const services = b.finish();
    assert(services.types[last].kind == SomeipTypeKind.structure);
}

@("SomeipServicesBuilder.finish: the elements of an enumeration by their value, the first of one value first")
unittest
{
    SomeipServicesBuilder b;
    const e = b.addType(SomeipType("E", SomeipTypeKind.enumeration, 1,
            elements: [SomeipEnumElement(3, "C"), SomeipEnumElement(1, "A"), SomeipEnumElement(3, "C2"),
            SomeipEnumElement(2, "B")]));
    const services = b.finish();
    assert(services.types[e].elements == [SomeipEnumElement(1, "A"), SomeipEnumElement(2, "B"),
        SomeipEnumElement(3, "C"), SomeipEnumElement(3, "C2")]);
}

@("SomeipServicesBuilder.finish: cycles inside a long chain of types, those before and after them kept")
unittest
{
    SomeipServicesBuilder b;
    const u8 = b.addType(number("UINT8", SomeipTypeKind.unsigned, 1));
    uint last = u8;
    foreach (i; 0 .. 50_000)
        last = b.addType(structure("S", value("m", last)));
    // A ring of 50 000 types hanging off the chain
    const first = b.addType(structure("R"));
    uint ring = first;
    foreach (i; 0 .. 50_000)
        ring = b.addType(structure("R", value("m", ring)));
    b.type(first).members = [value("m", ring), value("chain", last)];
    const top = b.addType(structure("Top", value("r", ring)));
    const services = b.finish();
    assert(services.types[last].kind == SomeipTypeKind.structure);
    assert(services.types[first].kind == SomeipTypeKind.unsupported);
    assert(services.types[ring].kind == SomeipTypeKind.unsupported);
    assert(services.types[top].kind == SomeipTypeKind.structure);
}
