//! What a program returns (docs/stories/lazy-engine.md, stage 7): any structure of arrays and
//! objects of JS, its leaves values of the engine (log_algebra/value), texts, booleans and logs (by the ids of their
//! documents: a field of an investigation keeps a log so). One
//! value returned alone is a structure of one leaf. It is what an answer shows, a field of an investigation keeps and
//! gives back read again: as it was, but a set kept with its query (follows), which a field read gives
//! with the records its query finds since. A field keeps each array and object of plain values (isPlain) as one
//! node of JSON (packed: a value of the engine weighs hundreds of bytes, a number in JSON a few).
module log_script.script_result;

import domain.document_id : DocumentId;
import log_algebra.caveats : Caveats;
import log_algebra.log_ref : LogRef;
import log_algebra.record_node : RecordNode;
import log_algebra.value : EngineValue = Value;
import std.typecons : Rebindable;

//! A node of what a program returns
struct ScriptResult
{
    //! What it is
    enum Kind : ubyte
    {
        value, //!< a value of the engine (a number and null too)
        text, //!< a string
        flag, //!< true or false
        array, //!< `items`
        object, //!< `items` under `names`
        log, //!< a log (`log`): what an investigation holds, named by the id of its document
        //! an array of plain values (isPlain) as JSON (`json`), of `count` items; only in a field kept (made by packed
        //! as InvestigationFields keeps it), never in what a program returns
        packedArray,
        //! an object of plain values as JSON (`json`), its fields `names` (no `items`); only in a field kept, as
        //! packedArray
        packedObject,
    }

    Kind kind;
    //! value: the value; of the others: no value, its caveats those of the plain numbers, texts and
    //! counts the program asked for
    EngineValue value;
    //! value of a set that may gain records (log_algebra/node_reading.mayGain: one returned as it was described, a
    //! slice too): the query it was found by, to go on with as its log grows (a field read; one with a slice is found anew);
    //! null for a list of records (a snapshot(), a set of an operation computed at once) and other values. Kept by a
    //! session and read by its programs at once: its nodes are immutable, and the uses each program counts are its
    //! own (NodeUses)
    Rebindable!(const RecordNode) query;
    string text; //!< text
    bool flag;
    string[] names; //!< object, packedObject: of its fields, in order
    ScriptResult[] items; //!< array, object
    DocumentId log; //!< log
    string json; //!< packedArray, packedObject: the text of JSON of the values, with their names in order
    size_t count; //!< packedArray: its items

    //! @returns the leaf of `value`
    static ScriptResult of(EngineValue value)
    {
        return ScriptResult(Kind.value, value);
    }

    //! @returns the leaf of the string `text`
    static ScriptResult of(string text)
    {
        ScriptResult result = {kind: Kind.text, text: text};
        return result;
    }

    //! @returns the leaf of true or false
    static ScriptResult of(bool flag)
    {
        ScriptResult result = {kind: Kind.flag, flag: flag};
        return result;
    }

    //! @returns the leaf of the log `log`
    static ScriptResult ofLog(DocumentId log)
    {
        ScriptResult result = {kind: Kind.log, log: log};
        return result;
    }

    //! @returns the array of `items`
    static ScriptResult arrayOf(ScriptResult[] items)
    {
        ScriptResult result = {kind: Kind.array, items: items};
        return result;
    }

    //! @returns the object of the fields `names` with the values `items`
    static ScriptResult objectOf(string[] names, ScriptResult[] items)
    {
        assert(names.length == items.length);
        ScriptResult result = {kind: Kind.object, names: names, items: items};
        return result;
    }

    //! @returns its items: of an array or an object, packed or not; 0 of a leaf
    size_t length() const pure nothrow @nogc
    {
        final switch (kind)
        {
        case Kind.array:
        case Kind.object:
            return items.length;
        case Kind.packedArray:
            return count;
        case Kind.packedObject:
            return names.length;
        case Kind.value:
        case Kind.text:
        case Kind.flag:
        case Kind.log:
            return 0;
        }
    }

    //! @returns the field `name` of an object, not packed (a packed one has no items to point at); null if it has
    //!   none
    const(ScriptResult)* field(string name) const return
    {
        if (kind != Kind.object)
            return null;
        foreach (i, n; names)
            if (n == name)
                return &items[i];
        return null;
    }

    //! @brief Calls `each` for every value of the engine in it
    void eachValue(scope void delegate(ref const EngineValue) each) const
    {
        if (kind == Kind.value)
            each(value);
        else
            foreach (ref item; items)
                item.eachValue(each);
    }

    //! @returns whether it is a set kept with its query: a field read gives it with the records written since
    bool follows() const pure nothrow @nogc
    {
        return kind == Kind.value && query !is null;
    }

    //! @brief Calls `each` for every value of the engine in it that a field read gives as it was kept: not a set kept
    //!   with its query (it goes on with its log)
    void eachFixed(scope void delegate(ref const EngineValue) each) const
    {
        if (kind == Kind.value && !follows)
            each(value);
        else
            foreach (ref item; items)
                item.eachFixed(each);
    }

    //! @returns the caveats of all in it
    Caveats caveats() const
    {
        Caveats all = value.caveats.join(Caveats.init);
        foreach (ref item; items)
            all = all.join(item.caveats);
        return all;
    }

    //! @returns the bytes of memory it holds: what a place that keeps values counts them by
    size_t bytes() const
    {
        import log_algebra.record_node : bytesOfTree;
        import log_algebra.value : bytesOf;

        if (kind == Kind.value)
            return bytesOf(value) + (query is null ? 0 : bytesOfTree(query));
        size_t total = ScriptResult.sizeof + text.length + json.length;
        foreach (name; names)
            total += string.sizeof + name.length;
        foreach (ref item; items)
            total += item.bytes;
        return total;
    }

    //! @returns the logs its values are of (log_algebra/value, logsOf), each once
    immutable(LogRef)[] logs() const
    {
        import log_algebra.value : logsOf;
        import std.algorithm.searching : canFind;

        immutable(LogRef)[] all;
        eachValue((ref const EngineValue one) {
            foreach (log; logsOf(one))
                if (!all.canFind(log))
                    all ~= log;
        });
        return all;
    }

    //! @returns it with each array and object of plain values (isPlain) as one node of JSON, packedArray or
    //!   packedObject, the caveats of all in it its own; one with other values stays a node, its parts packed. Packed
    //!   from the leaves up, in one walk: a structure whose parts all came out plain joins their JSON. The values of
    //!   the engine are not copied: what it returns shares them (compacted copies them, to be kept)
    ScriptResult packed() const
    {
        import std.algorithm.searching : all;
        import std.array : appender;

        if (kind != Kind.array && kind != Kind.object)
            return cast() this; // shares its values, as the parts of a node below
        ScriptResult[] parts;
        parts.reserve(items.length);
        bool plain = names.all!isUtf8;
        foreach (ref item; items)
        {
            parts ~= item.packed;
            plain = plain && isPlain(parts[$ - 1]); // a leaf, or a part packed already: no walk below it
        }
        ScriptResult result;
        result.value.caveats = value.caveats.join(Caveats.init);
        if (!plain)
        {
            result.kind = kind;
            result.names = names.dup;
            result.items = parts;
            return result;
        }
        auto json = appender!string;
        const object = kind == Kind.object;
        json.put(object ? '{' : '[');
        foreach (i, ref part; parts)
        {
            if (i)
                json.put(',');
            if (object)
            {
                writeString(json, names[i]);
                json.put(':');
            }
            writeJson(json, part);
            result.value.caveats = result.value.caveats.join(part.value.caveats);
        }
        json.put(object ? '}' : ']');
        result.kind = object ? Kind.packedObject : Kind.packedArray;
        result.json = json[];
        if (object)
            result.names = names.dup;
        else
            result.count = parts.length;
        return result;
    }

    //! @returns it with its values in memory of their own, to be kept (log_algebra/value, compacted); a packed node
    //!   as it is
    ScriptResult compacted() const
    {
        import log_algebra.value : valueCompacted = compacted;

        if (kind == Kind.value)
        {
            EngineValue own = valueCompacted(value);
            auto copy = of(own);
            copy.query = query; // its sets of numbers have their own already (RecordNode.rebuiltWith)
            return copy;
        }
        ScriptResult copy;
        copy.kind = kind;
        copy.value.caveats = value.caveats.join(Caveats.init);
        copy.text = text;
        copy.flag = flag;
        copy.log = log;
        copy.json = json;
        copy.count = count;
        copy.names = names.dup;
        foreach (ref item; items)
            copy.items ~= item.compacted;
        return copy;
    }
}

//! @returns whether `node` is plain, to be kept as JSON (ScriptResult.packed): a text of UTF-8, true or false, null,
//!   a number (Number, Real; not checked to be finite: script_return.numberOf refuses one that is not before), an
//!   array or an object of plain values (empty too) with names of UTF-8, a packed node (packed parts are joined).
//!   Not plain: a time, a duration, a record, a set, a table, spans, windows, a log, and a text or a name not UTF-8
//!   (a lone surrogate of a string of JS comes as such)
bool isPlain(ref const ScriptResult node)
{
    import std.algorithm.searching : all;
    import std.sumtype : match;
    import log_algebra.table : NoValue;
    import log_algebra.value : Number, Real, Scalar;

    alias Kind = ScriptResult.Kind;
    final switch (node.kind)
    {
    case Kind.value:
        return !node.follows && node.value.value.match!((const Scalar s) => s.match!((const NoValue _) => true,
            (const Number _) => true, (const Real _) => true, _ => false), _ => false);
    case Kind.text:
        return isUtf8(node.text);
    case Kind.flag:
    case Kind.packedArray:
    case Kind.packedObject:
        return true;
    case Kind.log:
        return false;
    case Kind.array:
    case Kind.object:
        foreach (ref item; node.items)
            if (!isPlain(item))
                return false;
        return node.names.all!isUtf8;
    }
}

@("ScriptResult.compacted: a log keeps its id, alone and inside a structure")
unittest
{
    auto log = ScriptResult.ofLog(DocumentId(7));
    assert(log.compacted.kind == ScriptResult.Kind.log && log.compacted.log == DocumentId(7));
    const nested = ScriptResult.objectOf(["l"], [log]);
    assert(nested.compacted.items[0].log == DocumentId(7));
}

// Whether `text` is UTF-8, well formed (The Unicode Standard, table 3-7): no surrogate (0xD800..0xDFFF), no
// overlong form, nothing past 0x10FFFF. Told without an exception: a text cut inside a pair of JS is not rare
private bool isUtf8(string text) pure nothrow @nogc
{
    size_t i;
    while (i < text.length)
    {
        const c = cast(ubyte) text[i];
        if (c < 0x80)
        {
            ++i;
            continue;
        }
        size_t more; // bytes after the first
        ubyte low = 0x80, high = 0xBF; // of the second
        if (c >= 0xC2 && c <= 0xDF)
            more = 1;
        else if (c == 0xE0)
        {
            more = 2;
            low = 0xA0;
        }
        else if ((c >= 0xE1 && c <= 0xEC) || c == 0xEE || c == 0xEF)
            more = 2;
        else if (c == 0xED)
        {
            more = 2;
            high = 0x9F;
        }
        else if (c == 0xF0)
        {
            more = 3;
            low = 0x90;
        }
        else if (c >= 0xF1 && c <= 0xF3)
            more = 3;
        else if (c == 0xF4)
        {
            more = 3;
            high = 0x8F;
        }
        else
            return false;
        if (text.length - i <= more)
            return false;
        const second = cast(ubyte) text[i + 1];
        if (second < low || second > high)
            return false;
        foreach (k; 2 .. more + 1)
        {
            const b = cast(ubyte) text[i + k];
            if (b < 0x80 || b > 0xBF)
                return false;
        }
        i += more + 1;
    }
    return true;
}

// Writes `node`, a plain leaf (isPlain) or a packed node, as JSON to `to`: a number as exact as a double
private void writeJson(Out)(ref Out to, ref const ScriptResult node)
{
    import std.sumtype : match;
    import log_algebra.table : NoValue;
    import log_algebra.value : Number, Real, Scalar;

    alias Kind = ScriptResult.Kind;
    final switch (node.kind)
    {
    case Kind.value:
        node.value.value.match!((const Scalar s) => s.match!((const NoValue _) { to.put("null"); },
            (const Number n) { writeLong(to, n.value); }, (const Real r) { writeDouble(to, r.value); },
            (_) { assert(false, "not plain"); }), (_) { assert(false, "not plain"); });
        break;
    case Kind.text:
        writeString(to, node.text);
        break;
    case Kind.flag:
        to.put(node.flag ? "true" : "false");
        break;
    case Kind.packedArray:
    case Kind.packedObject:
        to.put(node.json);
        break;
    case Kind.log:
        assert(false, "not plain");
    case Kind.array:
    case Kind.object:
        assert(false, "packed from the leaves up: its parts are packed already");
    }
}

private void writeLong(Out)(ref Out to, long n)
{
    import std.format : formattedWrite;

    to.formattedWrite!"%d"(n);
}

// 17 digits: what reads back the same double (JSON.parse of JS), whatever the locale of C, nothing allocated
private void writeDouble(Out)(ref Out to, double n)
{
    import std.format : formattedWrite;

    to.formattedWrite!"%.17g"(n);
}

// A string of JSON: quotes, backslashes and control characters escaped, the rest as it is (UTF-8)
private void writeString(Out)(ref Out to, string text)
{
    import std.format : formattedWrite;

    to.put('"');
    foreach (char c; text)
        switch (c)
        {
        case '"':
            to.put(`\"`);
            break;
        case '\\':
            to.put(`\\`);
            break;
        case '\n':
            to.put(`\n`);
            break;
        case '\t':
            to.put(`\t`);
            break;
        case '\r':
            to.put(`\r`);
            break;
        default:
            if (c < 0x20)
                to.formattedWrite!"\\u%04x"(cast(uint) c);
            else
                to.put(c);
        }
    to.put('"');
}

version (unittest)
{
    import log_algebra.caveats : Caveats;
    import log_algebra.value : Datum, Moment, Number, Real, Scalar;
    import log_algebra.table : NoValue;

    private ScriptResult number(long n, Caveats caveats = Caveats.init)
    {
        return ScriptResult.of(EngineValue(Datum(Scalar(Number(n))), caveats));
    }

    private ScriptResult fraction(double n)
    {
        return ScriptResult.of(EngineValue(Datum(Scalar(Real(n)))));
    }

    private ScriptResult nothing()
    {
        return ScriptResult.of(EngineValue(Datum(Scalar(NoValue()))));
    }

    // The intervals {first, end} of a selection of a tab, `n` of them
    private ScriptResult intervals(size_t n)
    {
        ScriptResult[] items;
        foreach (i; 0 .. n)
            items ~= ScriptResult.objectOf(["first", "end"], [number(i * 10), number(i * 10 + 3)]);
        return ScriptResult.arrayOf(items);
    }
}

@("ScriptResult.packed: an array and an object of plain values are one node of JSON, the names in their order")
unittest
{
    alias Kind = ScriptResult.Kind;
    auto object = ScriptResult.objectOf(["b", "a"], [number(1), ScriptResult.of("x")]);
    const array = ScriptResult.arrayOf([object, ScriptResult.of(true), nothing, fraction(0.5),
        ScriptResult.arrayOf(null)]).packed;
    assert(array.kind == Kind.packedArray && array.count == 5 && array.items.length == 0, array.json);
    assert(array.json == `[{"b":1,"a":"x"},true,null,0.5,[]]`, array.json);
    const packedObject = object.packed;
    assert(packedObject.kind == Kind.packedObject && packedObject.names == ["b", "a"]
        && packedObject.json == `{"b":1,"a":"x"}`, packedObject.json);
    const empty = ScriptResult.objectOf(null, null).packed;
    assert(empty.kind == Kind.packedObject && empty.json == `{}`);
}

@("ScriptResult.packed: a structure with a time or a log stays a node, its plain parts packed; a leaf stays itself")
unittest
{
    alias Kind = ScriptResult.Kind;
    const withLog = ScriptResult.objectOf(["log", "sel"], [ScriptResult.ofLog(DocumentId(7)), intervals(1)]).packed;
    assert(withLog.kind == Kind.object && withLog.names == ["log", "sel"]);
    assert(withLog.items[0].kind == Kind.log && withLog.items[0].log == DocumentId(7));
    assert(withLog.items[1].kind == Kind.packedArray && withLog.items[1].json == `[{"first":0,"end":3}]`,
        withLog.items[1].json);
    auto time = ScriptResult.of(EngineValue(Datum(Scalar(Moment(5)))));
    const withTime = ScriptResult.arrayOf([time, ScriptResult.arrayOf([number(1)])]).packed;
    assert(withTime.kind == Kind.array && withTime.items[0].kind == Kind.value
        && withTime.items[1].kind == Kind.packedArray && withTime.items[1].json == `[1]`);
    assert(number(3).packed.kind == Kind.value && ScriptResult.of("x").packed.kind == Kind.text);
}

@("ScriptResult.packed: the caveats of its values and inner structures go to the node")
unittest
{
    const trimmed = Caveats(null, false, [DocumentId(2)]);
    auto inner = ScriptResult.arrayOf([number(1)]);
    inner.value.caveats = Caveats(null, true, null);
    const packed = ScriptResult.arrayOf([number(4, trimmed), inner]).packed;
    assert(packed.kind == ScriptResult.Kind.packedArray);
    assert(packed.value.caveats.trimmed == [DocumentId(2)] && packed.value.caveats.undecided);
    assert(packed.caveats.trimmed == [DocumentId(2)]);
}

@("ScriptResult.packed: texts and names escaped as JSON; one not UTF-8 (a lone surrogate of JS) is not packed")
unittest
{
    alias Kind = ScriptResult.Kind;
    const text = ScriptResult.arrayOf([ScriptResult.of("a\"b\\c\n\t\x01\x1fю€😀/")]).packed;
    assert(text.json == `["a\"b\\c\n\t\u0001\u001fю€😀/"]`, text.json);
    const proto = ScriptResult.objectOf(["__proto__", "x\"y"], [number(1), number(2)]).packed;
    assert(proto.json == `{"__proto__":1,"x\"y":2}`, proto.json);
    const surrogate = "\xED\xA0\x80";
    assert(ScriptResult.arrayOf([ScriptResult.of(surrogate)]).packed.kind == Kind.array);
    assert(ScriptResult.objectOf([surrogate], [number(1)]).packed.kind == Kind.object);
    foreach (bad; ["\xC0\x80", "\xE2\x82", "\xF4\x90\x80\x80", "\xFF", "ok\x80"])
        assert(ScriptResult.arrayOf([ScriptResult.of(bad)]).packed.kind == Kind.array, "not UTF-8");
    assert(ScriptResult.arrayOf([ScriptResult.of("\U0010FFFF\uFFFD")]).packed.kind == Kind.packedArray);
}

@("ScriptResult.packed: whole numbers written as they are, a fraction with as many digits as a double needs")
unittest
{
    const numbers = ScriptResult.arrayOf([number(9_007_199_254_740_992), number(-3), number(0), fraction(0.5),
        fraction(-2.25)]).packed;
    assert(numbers.json == `[9007199254740992,-3,0,0.5,-2.25]`, numbers.json);
}

@("ScriptResult.packed: a record or a set is not plain: the structure stays a node (a guard: never packed so far)")
unittest
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.value : RecordRef;

    const log = LogRef(DocumentId(1), 1);
    auto record = ScriptResult.of(EngineValue(Datum(Scalar(RecordRef(log, 3)))));
    auto set = ScriptResult.of(EngineValue(Datum(ComputedRecords(LogReading(log, 100), RecordNumbers.of([1, 2])))));
    foreach (leaf; [record, set])
    {
        const packed = ScriptResult.arrayOf([leaf, number(1)]).packed;
        assert(packed.kind == ScriptResult.Kind.array && packed.items.length == 2 && !isPlain(leaf));
    }
}

@("ScriptResult.length: the items of an array or an object, packed or not; field() of a packed object is null")
unittest
{
    auto object = ScriptResult.objectOf(["a", "b"], [number(1), number(2)]);
    auto array = ScriptResult.arrayOf([number(1), number(2), number(3)]);
    assert(object.length == 2 && array.length == 3 && number(1).length == 0);
    const packedObject = object.packed, packedArray = array.packed;
    assert(packedObject.length == 2 && packedArray.length == 3);
    assert(object.field("b") !is null && packedObject.field("b") is null, "a packed object has no items to point at");
}

@("ScriptResult.packed: weighs its node and its text; seven intervals under a kilobyte")
unittest
{
    const packed = intervals(7).packed;
    assert(packed.bytes == ScriptResult.sizeof + packed.json.length, "a packed node holds no items");
    assert(packed.bytes < 1024 && intervals(7).bytes > 6 * 1024);
}

@("ScriptResult.compacted: a packed node is kept as it is")
unittest
{
    const packed = ScriptResult.objectOf(["a"], [intervals(2)]).packed.compacted;
    assert(packed.kind == ScriptResult.Kind.packedObject && packed.names == ["a"]
        && packed.json == `{"a":[{"first":0,"end":3},{"first":10,"end":13}]}`, packed.json);
    const array = intervals(2).packed.compacted;
    assert(array.kind == ScriptResult.Kind.packedArray && array.count == 2);
}
