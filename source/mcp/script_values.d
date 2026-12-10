//! The named values of a session (docs/stories/scripts.md, stage 3): what run_script kept of
//! the answers of programs, under the names the model gave, for later programs (`saved("name")`).
//! ScriptValues keeps them while the session goes on, thread-safe (its lock a leaf: nothing is
//! called under it), within a number and a weight, never dropping one to make room; it knows no
//! log of the session (a program judges a set against its log when it reads it). The tools
//! list_values and forget_value are over it. A set and a record are kept by their numbers and
//! the reading of their log, a set that may gain records with its query too (ScriptResult.follows),
//! spans by theirs; a number, a time and a table by their value.
module mcp.script_values;

import log_algebra.value : EngineValue = Value;
import log_script.script_result : ScriptResult;
import mcp.logs : SessionLogs;
import mcp.script_answer : cutText;
import mcp.session : CallContext, Tool, ToolError, ToolResult;
import std.json : JSONValue;

//! The fields of an object list_values names, and the characters of each
private enum size_t fieldsListed = 10, fieldChars = 40;

//! A value kept
struct KeptValue
{
    string name;
    ScriptResult value; //!< as it was returned: one value or a structure
    size_t bytes; //!< its weight: what the limit counts
}

//! What keeping a value came to
struct Keeping
{
    bool kept;
    bool replaced; //!< there was a value under the name
    string why; //!< if not kept: in the words for the model
}

//! The values of one session, by name. Thread-safe
final class ScriptValues
{
    import core.sync.mutex : Mutex;

    //! The most values of a session and bytes of them, unless told otherwise (first guesses, to be tuned)
    enum size_t defaultValues = 100, defaultBytes = 64 << 20;

    private Mutex _lock;
    private KeptValue[] _values; // in the order they were first kept
    private size_t _bytes;
    private size_t _maxValues, _maxBytes;

    this(size_t maxValues = defaultValues, size_t maxBytes = defaultBytes)
    {
        _lock = new Mutex;
        _maxValues = maxValues;
        _maxBytes = maxBytes;
    }

    //! @throws ToolError if `name` is not a name of a value
    static void checkName(string name)
    {
        import std.ascii : isAlpha, isAlphaNum;
        import std.format : format;

        bool good = name.length >= 1 && name.length <= maxName && (name[0].isAlpha || name[0] == '_');
        foreach (c; name)
            good = good && (c.isAlphaNum || c == '_');
        if (!good)
            throw new ToolError(format!("the name %s is not allowed: a letter or _, then letters, digits or _, "
                ~ "at most %s characters")(JSONValue(name).toString, maxName));
    }

    //! @brief Keeps `value` under `name`, replacing the one there; not kept if it would pass a limit
    Keeping keep(string name, const EngineValue value)
    {
        return keep(name, ScriptResult.of(cast() value));
    }

    //! ditto, of what a program returned
    Keeping keep(string name, const ScriptResult value)
    {
        const weight = value.bytes + name.length; // as of its copy: judged before it is made
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            const refused = refusal(name, weight);
            if (!refused.kept)
                return refused;
        }
        auto own = value.compacted; // outside the lock: a big table takes a while

        _lock.lock();
        scope (exit)
            _lock.unlock();
        const refused = refusal(name, weight); // again: another call may have kept a value meanwhile
        if (!refused.kept)
            return refused;
        size_t at = _values.length;
        foreach (i, ref kept; _values)
            if (kept.name == name)
                at = i;
        const replaced = at < _values.length;
        const earlier = replaced ? _values[at].bytes : 0;
        if (replaced)
            _values[at] = KeptValue(name, own, weight);
        else
            _values ~= KeptValue(name, own, weight);
        _bytes = _bytes - earlier + weight;
        return Keeping(true, replaced);
    }

    // Why a value of `weight` bytes can't be kept under `name` now, or kept: under the lock
    private Keeping refusal(string name, size_t weight)
    {
        import mcp.log_tools : bytesText;
        import std.format : format;

        size_t at = _values.length;
        foreach (i, ref kept; _values)
            if (kept.name == name)
                at = i;
        const replaced = at < _values.length;
        const earlier = replaced ? _values[at].bytes : 0;
        const keeps = replaced ? format!" The name %s keeps its earlier value."(JSONValue(name).toString) : "";
        if (!replaced && _values.length >= _maxValues)
            return Keeping(false, false, format!("the session keeps %s values already, the most there is room for: "
                ~ "forget those you don't need with forget_value (list_values tells them)")(_values.length));
        if (_bytes - earlier + weight > _maxBytes)
            return Keeping(false, replaced, format!("the value takes %s and the values kept take %s of the %s there is "
                ~ "room for: forget those you don't need with forget_value (list_values tells them).%s")(
                    bytesText(weight), bytesText(_bytes - earlier), bytesText(_maxBytes), keeps));
        return Keeping(true, replaced);
    }

    //! @returns true and the value in `found` if there is one under `name`
    bool find(string name, out KeptValue found)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (ref kept; _values)
            if (kept.name == name)
            {
                found = kept;
                return true;
            }
        return false;
    }

    //! @returns the names, in the order the values were first kept
    string[] names()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        string[] found;
        foreach (ref kept; _values)
            found ~= kept.name;
        return found;
    }

    //! @brief Lets the value `name` go; @returns false if there was none, else its weight in `bytes`
    bool forget(string name, out size_t bytes)
    {
        import std.algorithm.mutation : remove;

        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (i, ref kept; _values)
            if (kept.name == name)
            {
                bytes = kept.bytes;
                _bytes -= kept.bytes;
                _values = _values.remove(i);
                return true;
            }
        return false;
    }

    //! @returns the values, in the order they were first kept
    KeptValue[] list()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _values.dup;
    }

    //! @returns the bytes of all of them
    size_t bytes()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _bytes;
    }

    //! @returns the most bytes of values it keeps
    size_t maxBytes() const
    {
        return _maxBytes;
    }
}

//! The most characters of the name of a value
enum size_t maxName = 32;

//! @returns the tools list_values and forget_value over `values`, the logs of the session `logs`
//!   telling which of the sets are no longer of a log there
Tool[] scriptValueTools(SessionLogs logs, ScriptValues values)
{
    import mcp.session : ToolAnnotations;
    import std.json : parseJSON;

    Tool list = {
        name: "list_values", title: "List the values kept",
        description: "List the values run_script kept under names (its `name` argument): the name, what it is "
            ~ "(a record set or a record of a log, spans of a log, a number, a time, a table, windows of time, an array or an object of such values), its size, "
            ~ "whether a set goes on with its log (it was returned as found, not by snapshot(): `saved(\"name\")` "
            ~ "reads the records written since too), and whether "
            ~ "a set, a record, spans or a table of sets is stale: its log was closed or read anew, so `saved(\"name\")` no longer reads it, nor an array or an object that holds one. Numbers, times, strings, tables of values and windows of time are never stale. The values themselves are read by a program: "
            ~ "`return saved(\"name\")`.",
        inputSchema: parseJSON(`{"type": "object", "properties": {}}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"values": {"type": "array", "items": {
            "type": "object", "properties": {"name": {"type": "string"}, "kind": {"type": "string"},
                "log": {"type": "integer"}, "count": {"type": "integer"}, "value": {"type": "number"},
                "parts": {"type": "array", "items": {"type": "string"}},
                "record": {"type": "integer"}, "utc": {"type": "string"},
                "bytes": {"type": "integer"}, "stale": {"type": "boolean"}, "why": {"type": "string"},
                "follows": {"type": "boolean"}},
            "required": ["name", "kind", "bytes"]}},
            "bytes": {"type": "integer"}, "limit": {"type": "integer"},
            "notes": {"type": "array", "items": {"type": "string"}}}, "required": ["values"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => listValues(logs, values),
    };
    Tool forget = {
        name: "forget_value", title: "Forget a value",
        description: "Forget a value run_script kept under a name, to free its room: there is room for a limited "
            ~ "number of values, and none is dropped to make room for another. A name nothing is kept under is "
            ~ "already forgotten, not an error.",
        inputSchema: parseJSON(`{"type": "object", "properties": {"name": {"type": "string",
            "description": "The name the value was kept under"}}, "required": ["name"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"forgotten": {"type": "boolean"},
            "bytes": {"type": "integer"}, "notes": {"type": "array", "items": {"type": "string"}}},
            "required": ["forgotten"]}`),
        annotations: ToolAnnotations(false, false, true),
        run: (const JSONValue arguments, CallContext context) => forgetValue(values, arguments),
    };
    return [list, forget];
}

// The answer of forget_value
private ToolResult forgetValue(ScriptValues values, const JSONValue arguments)
{
    import mcp.arguments : Arguments;
    import mcp.log_tools : bytesText;
    import mcp.session : notedResult;
    import std.format : format;

    auto args = Arguments(arguments, ["name"]);
    const name = args.text("name");
    ScriptValues.checkName(name);
    size_t freed;
    if (!values.forget(name, freed))
        return notedResult(format!"Value %s is not kept: nothing to forget"(JSONValue(name).toString), "", "",
            JSONValue(["forgotten": JSONValue(false)]));
    JSONValue data = ["forgotten": JSONValue(true), "bytes": JSONValue(cast(long) freed)];
    return notedResult(format!"Value %s forgotten, %s freed"(JSONValue(name).toString, bytesText(freed)), "", "", data);
}

// The answer of list_values
private ToolResult listValues(SessionLogs logs, ScriptValues values)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.spans : SpanSet;
    import log_algebra.table : Table;
    import log_algebra.time_windows : TimeWindows;
    import log_algebra.value : Moment, Number, Real, RecordRef, Scalar;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.range : take;
    import mcp.log_tools : bytesText;
    import mcp.log_tools : realText;
    import utils.iso_time : isoUtcText;
    import mcp.session : notedResult;
    import std.format : format;
    import std.sumtype : match;

    uint[uint] generations; // of the logs open
    foreach (ref info; logs.list)
        generations[info.id.toInt] = info.generation;
    const kept = values.list;
    if (kept.length == 0)
        return notedResult("No values kept: name the answer of a program with the `name` argument of run_script to keep it",
            "", "", JSONValue(["values": JSONValue(JSONValue[].init), "bytes": JSONValue(0L),
            "limit": JSONValue(cast(long) values.maxBytes)]));
    string rows;
    JSONValue[] items;
    foreach (ref one; kept)
    {
        JSONValue item = ["name": JSONValue(one.name), "bytes": JSONValue(cast(long) one.bytes)];
        string what;
        const of = one.value.logs; // its numbers are of these logs

        void single() { one.value.value.value.match!((const ComputedRecords set) {
            const log = set.reading.log.log.toInt, count = set.numbers.length;
            item["kind"] = "records";
            item["log"] = cast(long) log;
            item["count"] = cast(long) count;
            what = format!"%,d record%s of log %s"(count, count == 1 ? "" : "s", log);
            if (one.value.follows)
            {
                item["follows"] = true;
                what ~= ", goes on with the log";
            }
        }, (const Scalar s) {
            s.match!((const Number n) {
                item["kind"] = "number";
                item["value"] = n.value;
                what = format!"number %s"(n.value);
            }, (const Real r) {
                item["kind"] = "number";
                item["value"] = r.value;
                what = "number " ~ realText(r.value);
            }, (const Moment m) {
                item["kind"] = "time";
                item["utc"] = isoUtcText(m.ns);
                what = "time " ~ isoUtcText(m.ns);
            }, (const RecordRef r) {
                item["kind"] = "record";
                item["log"] = cast(long) r.log.log.toInt;
                item["record"] = cast(long) r.record;
                what = format!"record #%s of log %s"(r.record, r.log.log.toInt);
            }, (_) {
                item["kind"] = "value";
                what = "a value";
            });
        }, (const Table t) {
            item["kind"] = "table";
            item["count"] = cast(long) t.rowCount;
            what = format!"table of %,d row%s, %s field%s"(t.rowCount, t.rowCount == 1 ? "" : "s", t.fields.length,
                t.fields.length == 1 ? "" : "s");
            if (of.length == 1) // of its sets
            {
                item["log"] = cast(long) of[0].log.toInt;
                what ~= format!" of log %s"(of[0].log.toInt);
            }
        }, (const SpanSet s) {
            const count = s.spans.length;
            item["kind"] = "spans";
            item["count"] = cast(long) count;
            what = format!"%,d span%s"(count, count == 1 ? "" : "s");
            if (of.length == 1) // of one log, as a set of spans of a program is (SpanSet.onlyLog)
            {
                item["log"] = cast(long) of[0].log.toInt;
                what ~= format!" of log %s"(of[0].log.toInt);
            }
        }, (const TimeWindows w) {
            item["kind"] = "windows";
            item["count"] = cast(long) w.intervals.length;
            what = format!"%,d window%s of time"(w.intervals.length, w.intervals.length == 1 ? "" : "s");
        }); }

        final switch (one.value.kind)
        {
        case ScriptResult.Kind.value:
            single();
            break;
        case ScriptResult.Kind.text:
            item["kind"] = "text";
            what = "a string";
            break;
        case ScriptResult.Kind.flag:
            item["kind"] = "boolean";
            what = one.value.flag ? "true" : "false";
            break;
        case ScriptResult.Kind.array:
            item["kind"] = "array";
            item["count"] = cast(long) one.value.items.length;
            what = format!"array of %,d"(one.value.items.length);
            break;
        case ScriptResult.Kind.object:
            item["kind"] = "object";
            item["count"] = cast(long) one.value.names.length;
            auto first = one.value.names.take(fieldsListed).map!(n => cutText(n, fieldChars)).array;
            item["parts"] = JSONValue(first.map!(n => JSONValue(n)).array);
            what = format!"object of %-(%s, %)"(first);
            if (one.value.names.length > first.length)
                what ~= format!", … %,d more"(one.value.names.length - first.length);
            break;
        }
        // Stale: its numbers are of a log closed, or read anew since; of an array or an object, one such
        // number fails saved() of the whole
        const whole = one.value.kind == ScriptResult.Kind.array || one.value.kind == ScriptResult.Kind.object;
        foreach (log; of)
        {
            const now = log.log.toInt in generations;
            if (now !is null && *now == log.generation)
                continue;
            item["stale"] = true;
            item["why"] = now is null ? "the log is closed" : "the log was read anew";
            what ~= format!" (log %s %s: %s)"(log.log.toInt, now is null ? "is closed" : "was read anew",
                whole ? "saved() fails for the whole of it" : now is null ? "its numbers are of nothing"
                : "its numbers no longer hold");
            break;
        }
        rows ~= format!"\n%s: %s, %s"(one.name, what, bytesText(one.bytes));
        items ~= item;
    }
    return notedResult(format!"%s value%s, %s of %s"(kept.length, kept.length == 1 ? "" : "s", bytesText(values.bytes),
        bytesText(values.maxBytes)), rows, "", JSONValue(["values": JSONValue(items),
        "bytes": JSONValue(cast(long) values.bytes), "limit": JSONValue(cast(long) values.maxBytes)]));
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.caveats : Caveats;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.value : Datum, Number, Scalar;
    import mcp.tool_testing : errorOf, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.json : parseJSON;
    import std.sumtype : match;

    // A set of the log `log` of the generation `generation`, of the records `numbers`
    private EngineValue setOf(uint log, uint generation, immutable(uint)[] numbers, Caveats caveats = Caveats.init)
    {
        return EngineValue(Datum(ComputedRecords(LogReading(LogRef(DocumentId(log), generation), 100),
            RecordNumbers.of(numbers))), caveats);
    }

    private EngineValue numberOf(long n)
    {
        return EngineValue(Datum(Scalar(Number(n))));
    }

    private struct Fixture
    {
        ToolFixture f;
        ScriptValues values;
        Tool[] tools;

        static Fixture make(string name)
        {
            Fixture x;
            x.f = ToolFixture.make(name);
            x.values = new ScriptValues;
            x.tools = scriptValueTools(x.f.logs, x.values);
            return x;
        }

        ToolResult call(string name, string arguments)
        {
            foreach (tool; tools)
                if (tool.name == name)
                    return tool.run(parseJSON(arguments), CallContext.init);
            assert(false, name);
        }
    }
}

@("ScriptValues.keep: kept under its name, found again with its caveats, replaced under the same name")
unittest
{
    auto values = new ScriptValues;
    const caveats = Caveats(null, true);
    const first = values.keep("errors", setOf(3, 1, [4, 5, 9], caveats));
    assert(first.kept && !first.replaced && first.why.length == 0);
    KeptValue found;
    assert(values.find("errors", found) && found.name == "errors" && found.value.caveats == caveats);
    assert(found.bytes > 0 && values.bytes == found.bytes);
    assert(!values.find("other", found));

    const again = values.keep("errors", setOf(3, 1, [4]));
    assert(again.kept && again.replaced);
    assert(values.find("errors", found) && found.value.caveats == Caveats.init);
    assert(values.list.length == 1 && values.bytes == found.bytes, "the weight of the earlier one is let go");
    values.keep("count", numberOf(7));
    assert(values.names == ["errors", "count"] && values.list[1].name == "count");
}

@("ScriptValues.keep: a cut of a bigger set weighs its own numbers, in an array of its own")
unittest
{
    auto values = new ScriptValues;
    const whole = ComputedRecords(LogReading(LogRef(DocumentId(3), 1), 100), RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]));
    const slice = ComputedRecords(whole.reading, whole.numbers.cut(2, 5));
    values.keep("cut", EngineValue(Datum(slice)));
    KeptValue found;
    assert(values.find("cut", found));
    assert(found.bytes < 2 * (slice.bytes + EngineValue.sizeof + "cut".length), "not the array of the whole");
    found.value.value.value.match!((const ComputedRecords r) {
        assert(r.numbers.array == [2, 3, 4] && r.numbers.array.ptr !is slice.numbers.array.ptr, "a copy of its own");
    }, (_) { assert(false); });
}

@("ScriptValues.checkName: a letter or _, then letters, digits and _, at most 32")
unittest
{
    import std.array : replicate;

    foreach (good; ["a", "errors", "_x", "r1", "A_b_9", "a".replicate(32)])
        ScriptValues.checkName(good);
    foreach (bad; ["", "1a", "a b", "a-b", "é", "a".replicate(33), "a.b", "a\n"])
        assert(errorOf({ ScriptValues.checkName(bad); }).canFind("name"), bad);
}

@("ScriptValues.keep: past the number, nothing is kept and none is dropped; it says why")
unittest
{
    auto values = new ScriptValues(3);
    foreach (name; ["a", "b", "c"])
        assert(values.keep(name, numberOf(1)).kept);
    const full = values.keep("d", numberOf(1));
    assert(!full.kept && !full.replaced && full.why.canFind("3 values") && full.why.canFind("forget_value"), full.why);
    assert(values.names == ["a", "b", "c"]);
    assert(values.keep("b", numberOf(2)).kept, "a replacement takes no room for another name");
}

@("ScriptValues.keep: past the weight, nothing is kept; a replacement that doesn't fit leaves the earlier value")
unittest
{
    uint[] many;
    foreach (i; 0 .. 1000)
        many ~= i * 2; // written out: 4000 bytes
    const big = setOf(1, 1, cast(immutable) many);
    auto values = new ScriptValues(100, 10_000);
    assert(values.keep("a", big).kept && values.keep("b", big).kept);
    const refused = values.keep("c", big);
    assert(!refused.kept && refused.why.canFind("forget_value") && refused.why.canFind("KB"), refused.why);
    assert(values.names == ["a", "b"] && values.bytes <= values.maxBytes);

    auto small = new ScriptValues(100, 10_000);
    small.keep("a", numberOf(1));
    small.keep("b", big);
    const before = small.bytes;
    uint[] huge;
    foreach (i; 0 .. 3000)
        huge ~= i * 2;
    const bigger = small.keep("a", setOf(1, 1, cast(immutable) huge));
    assert(!bigger.kept && bigger.replaced && bigger.why.canFind("keeps its earlier value"), bigger.why);
    KeptValue found;
    assert(small.find("a", found) && found.value.value.value.match!((const Scalar _) => true, _ => false) && small.bytes == before);
}

@("ScriptValues.forget: the weight is given back; a name that is not there is no error")
unittest
{
    auto values = new ScriptValues;
    values.keep("a", numberOf(1));
    values.keep("b", numberOf(2));
    const both = values.bytes;
    size_t freed;
    assert(values.forget("a", freed) && freed > 0 && values.bytes == both - freed);
    assert(values.names == ["b"]);
    assert(!values.forget("a", freed) && values.names == ["b"]);
}

@("forget_value: forgets and says the weight; an unknown name is already gone, not an error")
unittest
{
    auto x = Fixture.make("forget_value");
    scope (exit)
        x.f.close();
    x.values.keep("errors", numberOf(5));
    const done = x.call("forget_value", `{"name": "errors"}`);
    assert(!done.isError && done.text.canFind("errors") && done.text.canFind("forgotten"), done.text);
    assert(done.structured["forgotten"].boolean && x.values.names.length == 0 && x.values.bytes == 0);
    const again = x.call("forget_value", `{"name": "errors"}`);
    assert(!again.isError && !again.structured["forgotten"].boolean && again.text.canFind("not kept"), again.text);
    assert(errorOf({ x.call("forget_value", `{"name": "no good"}`); }).canFind("name"));
}

@("ScriptValues.keep: windows of time are kept as every value is")
unittest
{
    import domain.time_search : TimeInterval;
    import log_algebra.time_windows : TimeWindows;

    auto values = new ScriptValues;
    assert(values.keep("w", EngineValue(Datum(TimeWindows.of([TimeInterval(1, 2)])))).kept);
    KeptValue found;
    assert(values.find("w", found) && found.value.value.value.match!(
        (const TimeWindows w) => w.intervals.length == 1, (_) => false));
}

@("ScriptValues.keep: a structure is weighed by all in it, a set in it in memory of its own")
unittest
{
    import log_script.script_result : ScriptResult;

    auto values = new ScriptValues;
    const whole = ComputedRecords(LogReading(LogRef(DocumentId(3), 1), 100), RecordNumbers.of([1, 2, 3, 4]));
    const slice = ComputedRecords(whole.reading, whole.numbers.cut(2, 4));
    auto structure = ScriptResult.objectOf(["name", "set"],
        [ScriptResult.of("a long enough name"), ScriptResult.of(EngineValue(Datum(slice)))]);
    assert(values.keep("s", structure).kept);
    KeptValue found;
    assert(values.find("s", found) && found.bytes > slice.bytes + "a long enough name".length);
    assert(found.value.logs == [LogRef(DocumentId(3), 1)]);
    found.value.field("set").value.value.match!((const ComputedRecords r) {
        assert(r.numbers.array == [2, 3] && r.numbers.array.ptr !is slice.numbers.array.ptr);
    }, (_) { assert(false); });
}

@("list_values: its description tells spans and a table of sets go stale too")
unittest
{
    auto x = Fixture.make("list_values_description");
    scope (exit)
        x.f.close();
    foreach (tool; x.tools)
        if (tool.name == "list_values")
            assert(tool.description.canFind("a set, a record, spans or a table of sets is stale"), tool.description);
}

@("list_values: each value with its kind, size and weight; none says how to keep one")
unittest
{
    auto x = Fixture.make("list_values");
    scope (exit)
        x.f.close();
    const none = x.call("list_values", `{}`);
    assert(none.text.canFind("No values kept") && none.text.canFind("name") && none.structured["values"].array.length == 0,
        none.text);
    const log = x.f.openText(20).to!uint;
    const info = x.f.logs.info(log);
    x.values.keep("errors", setOf(log, info.generation, [1, 2, 3]));
    x.values.keep("total", numberOf(42));
    const listed = x.call("list_values", `{}`);
    assert(!listed.isError && listed.text.canFind("errors") && listed.text.canFind("3 records of log " ~ log.to!string)
        && listed.text.canFind("total") && listed.text.canFind("42"), listed.text);
    const items = listed.structured["values"].array;
    assert(items.length == 2 && items[0]["name"].str == "errors" && items[0]["kind"].str == "records"
        && items[0]["log"].integer == log && items[0]["count"].integer == 3 && items[0]["bytes"].integer > 0
        && ("stale" !in items[0].object));
    assert(items[1]["kind"].str == "number" && items[1]["value"].integer == 42);
    assert(listed.structured["bytes"].integer == x.values.bytes);
}

@("list_values: a set kept with its query is said to go on with its log; a list is not")
unittest
{
    import log_algebra.log_ref : LogRef;
    import log_algebra.record_node : RecordNode;

    auto x = Fixture.make("list_values_follows");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20).to!uint;
    const info = x.f.logs.info(log);
    auto query = ScriptResult.of(setOf(log, info.generation, [1, 2]));
    query.query = RecordNode.all(LogRef(DocumentId(log), info.generation));
    x.values.keep("errors", query);
    x.values.keep("old", setOf(log, info.generation, [1, 2]));
    const listed = x.call("list_values", `{}`);
    const items = listed.structured["values"].array;
    assert(items[0]["follows"].boolean && "follows" !in items[1].object, listed.structured.toString);
    assert(listed.text.canFind("errors: 2 records of log " ~ log.to!string ~ ", goes on with the log")
        && !listed.text.canFind("old: 2 records of log " ~ log.to!string ~ ", goes on"), listed.text);
}

@("list_values: a set of a log closed or read anew is said to be stale")
unittest
{
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import std.path : buildPath;

    auto x = Fixture.make("list_values_stale");
    scope (exit)
        x.f.close();
    const closing = x.f.openText(5).to!uint;
    x.values.keep("closed", setOf(closing, x.f.logs.info(closing).generation, [1]));
    x.f.logs.close(closing);
    const reread = x.f.openText(5).to!uint;
    x.values.keep("anew", setOf(reread, x.f.logs.info(reread).generation, [1]));
    auto old = x.f.store.replace(DocumentId(reread), new LogDocument(buildPath(x.f.folder, "text.log"), FormatChoice.init));
    destroy(old);
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs;

        const deadline = MonoTime.currTime + 3000.msecs;
        while (!x.f.logs.info(reread).state.loaded && MonoTime.currTime < deadline)
        {
            x.f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    }
    const listed = x.call("list_values", `{}`);
    assert(listed.text.canFind("log " ~ closing.to!string ~ " is closed"), listed.text);
    assert(listed.text.canFind("log " ~ reread.to!string ~ " was read anew"), listed.text);
    foreach (item; listed.structured["values"].array)
        assert(item["stale"].boolean, item["name"].str);
}

@("list_values: windows are of no log, so never stale; an object holding a set of a log closed is, as a whole")
unittest
{
    import domain.time_search : TimeInterval;
    import log_algebra.time_windows : TimeWindows;
    import log_script.script_result : ScriptResult;

    auto x = Fixture.make("list_values_windows");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5).to!uint;
    const generation = x.f.logs.info(log).generation;
    const reading = LogReading(LogRef(DocumentId(log), generation), 5);
    x.values.keep("windows", EngineValue(Datum(TimeWindows.of([TimeInterval(1, 2)], [reading]))));
    x.values.keep("both", ScriptResult.objectOf(["total", "set"],
        [ScriptResult.of(numberOf(2)), ScriptResult.of(setOf(log, generation, [1]))]));
    x.f.logs.close(log);
    const listed = x.call("list_values", `{}`);
    foreach (item; listed.structured["values"].array)
        assert(("stale" in item.object) is null ? item["name"].str == "windows" : item["name"].str == "both",
            listed.text);
    assert(listed.text.canFind("is closed: saved() fails for the whole of it"), listed.text);
}

@("list_values: an object of many fields names the first ten and how many more, a long name cut")
unittest
{
    import log_script.script_result : ScriptResult;
    import std.array : replicate;

    auto x = Fixture.make("list_values_fields");
    scope (exit)
        x.f.close();
    string[] names = ["n".replicate(1000)];
    ScriptResult[] items = [ScriptResult.of(numberOf(0))];
    foreach (i; 1 .. 500)
    {
        names ~= "field" ~ i.to!string;
        items ~= ScriptResult.of(numberOf(i));
    }
    x.values.keep("many", ScriptResult.objectOf(names, items));
    const listed = x.call("list_values", `{}`);
    const item = listed.structured["values"][0];
    assert(item["parts"].array.length == 10 && item["count"].integer == 500, item.toString);
    assert(listed.text.length < 600 && listed.text.canFind("field9, … 490 more"), listed.text);
}

@("list_values: a table of sets is of the log of its sets, stale when it is closed")
unittest
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;

    auto x = Fixture.make("list_values_table_sets");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20).to!uint;
    const reading = LogReading(LogRef(DocumentId(log), x.f.logs.info(log).generation), 20);
    auto builder = TableBuilder([Field("col.level", CellType.text), Field("count", CellType.integer),
        Field("records", CellType.records)]);
    builder.addRow([Cell("info"), Cell(2L), Cell(ComputedRecords(reading, RecordNumbers.of([1, 3])))]);
    assert(x.values.keep("groups", EngineValue(Datum(builder.build()))).kept);
    const listed = x.call("list_values", `{}`);
    assert(listed.text.canFind("groups: table of 1 row, 3 fields of log " ~ log.to!string), listed.text);
    const item = listed.structured["values"][0];
    assert(item["kind"].str == "table" && item["log"].integer == log && "stale" !in item.object);
    x.f.logs.close(log);
    const later = x.call("list_values", `{}`);
    assert(later.structured["values"][0]["stale"].boolean && later.text.canFind("is closed"), later.text);
}

@("list_values: spans of a log, how many, stale when it is closed")
unittest
{
    import log_algebra.key : Key;
    import log_algebra.log_ref : LogReading;
    import log_algebra.spans : Span, SpanSet;
    import utils.interval_set : Interval;

    auto x = Fixture.make("list_values_spans");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20).to!uint;
    const reading = LogReading(LogRef(DocumentId(log), x.f.logs.info(log).generation), 20);
    const spans = SpanSet.of([Span(DocumentId(log), 0, 5), Span(DocumentId(log), 7, 3)],
        [reading], Key.none);
    assert(x.values.keep("sessions", EngineValue(Datum(spans))).kept);
    const listed = x.call("list_values", `{}`);
    assert(listed.text.canFind("sessions: 2 spans of log " ~ log.to!string), listed.text);
    const item = listed.structured["values"][0];
    assert(item["kind"].str == "spans" && item["log"].integer == log && item["count"].integer == 2
        && "stale" !in item.object, item.toString);
    x.f.logs.close(log);
    const later = x.call("list_values", `{}`);
    assert(later.structured["values"][0]["stale"].boolean && later.text.canFind("is closed"), later.text);
}

@("list_values: a time, a fraction, a record and a table, each with what it is; a record of a log closed is stale")
unittest
{
    import log_algebra.table : Cell, CellType, Field, TableBuilder;
    import log_algebra.value : Moment, Real, RecordRef;

    auto x = Fixture.make("list_values_kinds");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20).to!uint;
    const ref_ = LogRef(DocumentId(log), x.f.logs.info(log).generation);
    auto builder = TableBuilder([Field("record", CellType.integer), Field("col.payload", CellType.text)]);
    builder.addRow([Cell(1L), Cell("connected")]);
    builder.addRow([Cell(2L), Cell("retry")]);
    assert(x.values.keep("start", EngineValue(Datum(Scalar(Moment(1_762_161_591_123_000_000))))).kept);
    assert(x.values.keep("ratio", EngineValue(Datum(Scalar(Real(0.25))))).kept);
    assert(x.values.keep("first", EngineValue(Datum(Scalar(RecordRef(ref_, 4))))).kept);
    assert(x.values.keep("rows", EngineValue(Datum(builder.build()))).kept);
    const listed = x.call("list_values", `{}`);
    assert(listed.text.canFind("start: time 2025-11-03T09:19:51.123+00:00")
        && listed.text.canFind("ratio: number 0.25") && listed.text.canFind("first: record #4 of log " ~ log.to!string)
        && listed.text.canFind("rows: table of 2 rows, 2 fields"), listed.text);
    const items = listed.structured["values"].array;
    assert(items[0]["kind"].str == "time" && items[0]["utc"].str == "2025-11-03T09:19:51.123+00:00");
    assert(items[1]["kind"].str == "number" && items[1]["value"].floating == 0.25);
    assert(items[2]["kind"].str == "record" && items[2]["log"].integer == log && items[2]["record"].integer == 4
        && "stale" !in items[2].object);
    assert(items[3]["kind"].str == "table" && items[3]["count"].integer == 2);
    x.f.logs.close(log);
    const later = x.call("list_values", `{}`);
    assert(later.structured["values"][2]["stale"].boolean && later.text.canFind("is closed"), later.text);
    assert("stale" !in later.structured["values"][3].object, "a table is of no log");
}
