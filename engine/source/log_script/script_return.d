//! What a program returned, or wrote to a field of its investigation, read from the values of JS into a ScriptResult
//! before the program ends: arrays and plain objects walked to any depth, the sets in them computed, under the limits
//! of the program, a number not finite null as JSON.stringify writes it; and what can't be a result refused, with the
//! path to it. By the same rules, a snapshot of a field
//! read (Snapshot) and whether a value is still what it was (unchanged): a field the program changed is written.
module log_script.script_return;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.core_error : coreErrorOf;
import log_algebra.value : Datum, EngineValue = Value, Number, Real, Scalar;
import log_algebra.table : NoValue;
import log_algebra.record_node : RecordNode;
import log_algebra.node_reading : mayGain, readsRecords;
import log_script.script_api : force, hold, ScriptRun;
import log_script.script_kinds : JsMoment, JsRecord, JsSpans, JsTable, JsWindows;
import log_script.script_error : ScriptError, ScriptErrorKind;
import log_script.script_result : KeptQuery, ScriptResult;
import quickjs_ng;

//! What a program returned can't be read: why
package class ReturnRefused : Exception
{
    ScriptError error;

    this(ScriptError error, string file = __FILE__, size_t line = __LINE__)
    {
        super(error.message, file, line);
        this.error = error;
    }
}

//! The most arrays and objects in one another a result may have: what the stack of its reader holds
package enum size_t maxResultDepth = 100;

//! @returns what the program returned
//! @throws ReturnRefused for what can't be returned, or once the run has to stop (its fault latched);
//!   JSException of a getter of it that threw
package ScriptResult returnedResult(ref Context context, ref ScriptRun run, ref Value result)
{
    if (result.isUndefined)
        throw refused("the program returned nothing", Reading.returned);
    auto walk = Walk(context, &run, Reading.returned);
    auto read = walk.node(result, "return");
    // The caveats of what it asked and got as a plain number go with every value, as with one alone
    if (read.kind != ScriptResult.Kind.value)
        read.value.caveats = run.tally.caveats;
    return read;
}

//! @returns what the program wrote to a field of its investigation, `value`, at `path` (investigation.errors)
//! @throws ReturnRefused for what can't be kept, or once the run has to stop (its fault latched): the run tells
//!   which; JSException of a getter of it that threw
package ScriptResult fieldResult(ref Context context, ref ScriptRun run, ref Value value, string path)
{
    auto walk = Walk(context, &run, Reading.field);
    auto read = walk.node(value, path);
    if (read.kind != ScriptResult.Kind.value)
        read.value.caveats = run.tally.caveats;
    return read;
}

// What Walk reads: what the program returned, or a field of its investigation, each refused in words of its own
private enum Reading : bool
{
    returned,
    field,
}

// What can't be returned, or kept in a field of an investigation
private ReturnRefused refused(string message, Reading reading)
{
    return new ReturnRefused(ScriptError(ScriptErrorKind.script, message, null, reading == Reading.field
        ? "a field keeps values of the record sets, numbers, strings, true or false, null, or arrays and objects of them"
        : "end it with `return` of values of the record sets, numbers, strings, true or false, null, or arrays and "
        ~ "objects of them"));
}

private struct Walk
{
    Context context;
    ScriptRun* run;
    Reading reading;
    void*[] open; // the arrays and objects being read: one among them again is a cycle

    private ReturnRefused refused(string message)
    {
        return .refused(message, reading);
    }

    ScriptResult node(ref Value v, string path)
    {
        if (run.faults.failed || run.host.stop.requested)
            throw refused("stopped"); // the run says why
        if (v.isNull || v.isUndefined)
            return leaf(Datum(Scalar(NoValue())));
        if (v.isBool)
            return ScriptResult.of(v.to!bool);
        if (v.isNumber)
            return numberOf(v.to!double, path);
        if (v.isString)
        {
            auto text = v.to!string;
            hold(*run, text.length);
            return ScriptResult.of(text);
        }
        if (v.isObject)
            return objectOf(v, path);
        throw refused(path ~ " is " ~ noValue);
    }

    // What a value that can't be read is not
    private string noValue() const
    {
        return reading == Reading.field ? "no value a field can keep" : "no value that can be returned";
    }

    private ScriptResult leaf(Datum datum)
    {
        return ScriptResult.of(EngineValue(datum, run.tally.caveats));
    }

    private ScriptResult leaf(Datum datum, Caveats own)
    {
        return ScriptResult.of(EngineValue(datum, own.join(run.tally.caveats)));
    }

    private ScriptResult numberOf(double number, string path)
    {
        import std.math : abs, floor, isFinite;

        if (number == floor(number) && abs(number) <= 2.0 ^^ 53)
            return leaf(Datum(Scalar(Number(cast(long) number))));
        if (isFinite(number))
            return leaf(Datum(Scalar(Real(number))));
        // NaN or an infinity: null, as JSON.stringify writes it. It was refused: a program's 0 / 0 failed the whole
        // answer (docs/stories/top-messages-pages.md, the errors of a series)
        return leaf(Datum(Scalar(NoValue())));
    }

    private ScriptResult objectOf(ref Value v, string path)
    {
        import std.format : format;

        auto set = run.classes.records.tryUnwrap(v);
        if (!set.isNull)
        {
            try
            {
                const node = set.get.node;
                const found = force(*run, node, "return");
                auto result = leaf(Datum(found.value), found.caveats);
                // Kept (a field), a set that may gain records goes on with its log, and one chosen by what is in the
                // records is chosen again where their texts changed (all of them once the log is decoded another way, the
                // last one once it got more text): its query goes with it. A set
                // of this run read of a query kept (a field) is rebuilt as that query, so the query of one found of it
                // holds no numbers of this run
                const query = RecordNode.rebuiltWith(node, (const RecordNode n) => run.queries.queryOf(n));
                const snapshot = found.value.reading.snapshot, grows = mayGain(node, snapshot);
                if (grows || readsRecords(query))
                {
                    const source = run.host.logs.of(node.log.log, path);
                    result.query = KeptQuery(query, source.textsOf(snapshot), grows, run.queries.outdated(node, source));
                }
                return result;
            }
            catch (Exception e)
            {
                auto error = coreErrorOf(e, "return");
                error.where = path;
                run.faults.latch(error, run.host.stop);
                throw refused("stopped");
            }
        }
        auto time = run.classes.moment.tryUnwrap(v);
        if (!time.isNull)
            return leaf(Datum(Scalar(time.get.time.value)), time.get.time.caveats);
        auto record = run.classes.record.tryUnwrap(v);
        if (!record.isNull)
            return leaf(Datum(Scalar(record.get.record.value)), record.get.record.caveats);
        auto table = run.classes.table.tryUnwrap(v);
        if (!table.isNull)
            return leaf(Datum(table.get.table.value), table.get.table.caveats);
        auto windows = run.classes.windows.tryUnwrap(v);
        if (!windows.isNull)
            return leaf(Datum(windows.get.windows.value), windows.get.windows.caveats);
        auto spans = run.classes.spans.tryUnwrap(v);
        if (!spans.isNull)
            return leaf(Datum(spans.get.spans.value), spans.get.spans.caveats);
        auto log = run.classes.log.tryUnwrap(v);
        if (!log.isNull)
            return ScriptResult.ofLog(log.get.id);
        return containerOf(v, path);
    }

    private ScriptResult containerOf(ref Value v, string path)
    {
        import std.algorithm.searching : canFind;
        import std.format : format;

        const array = v.isArray;
        // A plain object, an instance of a class of the program too; not a Date, a Map, a function...
        if (!array && JS_GetClassID(v.raw) != plainObject)
        {
            if (JS_IsDate(v.raw))
                throw refused(path ~ " is a Date, " ~ noValue ~ ": take its toISOString()");
            if (JS_IsFunction(context.handle, v.raw))
                throw refused(path ~ " is a function, " ~ noValue ~ ": a method is called (t.count(), not "
                    ~ "t.count); the first record of a set is set.at(0), its number set.first, of a row of a table row.first");
            if (!run.classes.column.tryUnwrap(v).isNull || !run.classes.regex.tryUnwrap(v).isNull
                    || !run.classes.predicate.tryUnwrap(v).isNull)
                throw refused(path ~ " is a column, a pattern or a predicate, " ~ noValue ~ ": give it "
                    ~ "to set.where(...)");
            throw refused(path ~ " is " ~ noValue ~ " (of a Map or a Set take [...m])");
        }
        auto self = cast(void*) v.raw.u.ptr;
        if (open.canFind(self))
            throw refused(path ~ " is in itself: a result with a cycle can't be written");
        if (open.length >= maxResultDepth)
            throw refused(format!"%s is nested too deep: %s arrays and objects in one another at most"(path,
                maxResultDepth));
        open ~= self;
        scope (exit)
            open = open[0 .. $ - 1];
        hold(*run, ScriptResult.sizeof);
        ScriptResult[] items;
        if (array)
        {
            long length;
            if (!v.tryLength(length))
                throw refused(path ~ " can't be read");
            foreach (i; 0 .. length)
            {
                auto item = v[cast(size_t) i];
                hold(*run, ScriptResult.sizeof);
                items ~= node(item, format!"%s[%s]"(path, i));
            }
            return ScriptResult.arrayOf(items);
        }
        string[] names;
        foreach (name; namesOf(v, path))
        {
            auto item = v[name];
            hold(*run, ScriptResult.sizeof + name.length);
            items ~= node(item, path ~ "." ~ name);
            names ~= name;
        }
        return ScriptResult.objectOf(names, items);
    }

    // The names of the fields of `v`: its own and enumerable ones, as JSON writes them
    private string[] namesOf(ref Value v, string path)
    {
        string[] names;
        if (!ownNames(context, v, names))
            throw refused(path ~ " can't be read");
        hold(*run, names.length * string.sizeof);
        if (run.faults.failed)
            throw refused("stopped");
        return names;
    }
}

//! The names of the own properties of an object of JS
enum OwnNames : bool
{
    enumerable = true, //!< as JSON writes them
    all = false, //!< enumerable or not
}

//! @returns in `names` the names of the own properties of the object `v` of `which`, in their order; false if
//!   they can't be read
package bool ownNames(ref Context context, ref Value v, out string[] names, OwnNames which = OwnNames.enumerable)
{
    JSPropertyEnum* found;
    uint count;
    if (JS_GetOwnPropertyNames(context.handle, &found, &count, v.raw,
            JS_GPN_STRING_MASK | (which == OwnNames.enumerable ? JS_GPN_ENUM_ONLY : 0)) < 0)
        return false;
    scope (exit)
        JS_FreePropertyEnum(context.handle, found, count);
    foreach (ref property; found[0 .. count])
    {
        size_t length;
        const text = JS_AtomToCStringLen(context.handle, &length, property.atom);
        if (text is null)
            return false;
        names ~= text[0 .. length].idup;
        JS_FreeCString(context.handle, text);
    }
    return true;
}

//! What a field of the investigation was when a program read it, to tell whether it changed (unchanged): its arrays and
//! objects as Walk reads them, its texts, numbers, true and false by value, null and undefined as one (both are
//! kept as null), a value of a class of the program by the value of the engine it holds, as bits (a set by its node:
//! two readings of one value are the same). Holds no value of JS: it outlives none of them. Counted in the memory of
//! the values of the program
package struct Snapshot
{
    enum Kind : ubyte
    {
        none, //!< null or undefined
        flag,
        number,
        text,
        records,
        moment,
        record,
        table,
        windows,
        spans,
        log,
        array,
        object,
        other, //!< what a field can't keep: never the same
    }

    Kind kind;
    double number; //!< of a number; of a flag 1 or 0
    string text; //!< of a text
    const(ubyte)[] bits; //!< of a value of a class: the bits of the value of the engine it holds
    string[] names; //!< object
    Snapshot[] items; //!< array, object
}

// The bits of `value`, a value of the engine a class of the program holds: two of them are the same value if their
// bits are (`is`)
private const(ubyte)[] bitsOf(T)(ref const T value) @trusted
{
    return (cast(const(ubyte)*) &value)[0 .. T.sizeof].idup;
}

//! @returns the snapshot of `v`, a value of the run `run`, as it is now; once the memory of the program is past its
//!   limit (run.faults), as far as it was taken
package Snapshot snapshotOf(ref Context context, ref ScriptRun run, ref Value v)
{
    alias Kind = Snapshot.Kind;
    Snapshot s;
    hold(run, Snapshot.sizeof);
    if (v.isNull || v.isUndefined)
        return s;
    if (v.isBool)
    {
        s.kind = Kind.flag;
        s.number = v.to!bool ? 1 : 0;
        return s;
    }
    if (v.isNumber)
    {
        s.kind = Kind.number;
        s.number = v.to!double;
        return s;
    }
    if (v.isString)
    {
        s.kind = Kind.text;
        s.text = v.to!string;
        hold(run, s.text.length);
        return s;
    }
    s.kind = Kind.other;
    if (!v.isObject)
        return s;
    if (classBits(run, v, s.kind, s.bits))
    {
        hold(run, s.bits.length);
        return s;
    }
    if (v.isArray)
    {
        long length;
        if (!v.tryLength(length))
            return s;
        s.kind = Kind.array;
        foreach (i; 0 .. length)
        {
            if (run.faults.failed)
                return s;
            auto item = v[cast(size_t) i];
            s.items ~= snapshotOf(context, run, item);
        }
    }
    else if (JS_GetClassID(v.raw) == plainObject && ownNames(context, v, s.names))
    {
        s.kind = Kind.object;
        hold(run, s.names.length * string.sizeof);
        foreach (name; s.names)
        {
            if (run.faults.failed)
                return s;
            auto item = v[name];
            s.items ~= snapshotOf(context, run, item);
        }
    }
    return s;
}

// The kind and the bits of `v` if it is a value of a class of the program that holds a value of the engine; false
// if it is none
private bool classBits(ref ScriptRun run, ref Value v, out Snapshot.Kind kind, out const(ubyte)[] bits)
{
    alias Kind = Snapshot.Kind;
    auto set = run.classes.records.tryUnwrap(v);
    if (!set.isNull)
    {
        kind = Kind.records;
        const node = set.get.node;
        bits = bitsOf(node);
        return true;
    }
    auto time = run.classes.moment.tryUnwrap(v);
    if (!time.isNull)
    {
        kind = Kind.moment;
        bits = bitsOf(time.get);
        return true;
    }
    auto record = run.classes.record.tryUnwrap(v);
    if (!record.isNull)
    {
        kind = Kind.record;
        bits = bitsOf(record.get);
        return true;
    }
    auto table = run.classes.table.tryUnwrap(v);
    if (!table.isNull)
    {
        kind = Kind.table;
        bits = bitsOf(table.get);
        return true;
    }
    auto windows = run.classes.windows.tryUnwrap(v);
    if (!windows.isNull)
    {
        kind = Kind.windows;
        bits = bitsOf(windows.get);
        return true;
    }
    auto spans = run.classes.spans.tryUnwrap(v);
    if (!spans.isNull)
    {
        kind = Kind.spans;
        bits = bitsOf(spans.get);
        return true;
    }
    auto log = run.classes.log.tryUnwrap(v);
    if (!log.isNull)
    {
        kind = Kind.log;
        bits = bitsOf(log.get);
        return true;
    }
    return false;
}

//! @returns whether `v`, a value of the run `run`, is still what `snapshot` was: what Walk reads of it is the same
//! @throws JSException of a getter of it that threw
package bool unchanged(ref Context context, ref ScriptRun run, ref const Snapshot snapshot, ref Value v)
{
    alias Kind = Snapshot.Kind;
    final switch (snapshot.kind)
    {
    case Kind.none:
        return v.isNull || v.isUndefined;
    case Kind.flag:
        return v.isBool && (v.to!bool ? 1 : 0) == snapshot.number;
    case Kind.number:
        return v.isNumber && v.to!double == snapshot.number;
    case Kind.text:
        return v.isString && v.to!string == snapshot.text;
    case Kind.records, Kind.moment, Kind.record, Kind.table, Kind.windows, Kind.spans, Kind.log:
        Kind kind;
        const(ubyte)[] bits;
        return classBits(run, v, kind, bits) && kind == snapshot.kind && bits == snapshot.bits;
    case Kind.array:
        long length;
        if (!v.isArray || !v.tryLength(length) || length != snapshot.items.length)
            return false;
        foreach (i, ref item; snapshot.items)
        {
            auto now = v[i];
            if (!unchanged(context, run, item, now))
                return false;
        }
        return true;
    case Kind.object:
        string[] names;
        if (!v.isObject || v.isArray || JS_GetClassID(v.raw) != plainObject || !ownNames(context, v, names)
                || names != snapshot.names)
            return false;
        foreach (i, ref item; snapshot.items)
        {
            auto now = v[names[i]];
            if (!unchanged(context, run, item, now))
                return false;
        }
        return true;
    case Kind.other:
        return false;
    }
}

// The class of a plain object of QuickJS (JS_CLASS_OBJECT)
private enum plainObject = 1;
