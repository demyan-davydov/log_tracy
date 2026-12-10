//! What a program returned, read from the values of JS into a ScriptResult before the program
//! ends: arrays and plain objects walked to any depth, the sets in them computed, under the
//! limits of the program; and what can't be a result refused, with the path to it.
module log_script.script_return;

import log_algebra.caveats : Caveats;
import log_algebra.core_error : coreErrorOf;
import log_algebra.value : Datum, EngineValue = Value, Number, Real, Scalar;
import log_algebra.table : NoValue;
import log_algebra.record_node : RecordNode;
import log_algebra.node_reading : mayGain;
import log_script.script_api : force, hold, ScriptRun;
import log_script.script_error : ScriptError, ScriptErrorKind;
import log_script.script_result : ScriptResult;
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
        throw refused("the program returned nothing");
    auto walk = Walk(context, &run);
    auto read = walk.node(result, "return");
    // The caveats of what it asked and got as a plain number go with every value, as with one alone
    if (read.kind != ScriptResult.Kind.value)
        read.value.caveats = run.tally.caveats;
    return read;
}

private ReturnRefused refused(string message)
{
    return new ReturnRefused(ScriptError(ScriptErrorKind.script, message, null,
        "end it with `return` of values of the record sets, numbers, strings, true or false, null, or arrays and "
        ~ "objects of them"));
}

private struct Walk
{
    Context context;
    ScriptRun* run;
    void*[] open; // the arrays and objects being read: one among them again is a cycle

    ScriptResult node(ref Value v, string path)
    {
        if (run.faults.failed || run.stop.requested)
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
        throw refused(path ~ " is no value that can be returned");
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
        throw refused(path ~ " is a number that is not finite");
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
                // A set that may gain records goes on with its log when kept (saved): its query goes with it. A set
                // of this run read of a query kept (saved) is rebuilt as that query, so the query of one found of it
                // holds no numbers of this run
                if (mayGain(node, found.value.reading.snapshot))
                    result.query = RecordNode.rebuiltWith(node, (const RecordNode n) => run.queries.queryOf(n));
                return result;
            }
            catch (Exception e)
            {
                auto error = coreErrorOf(e, "return");
                error.where = path;
                run.faults.latch(error, run.stop);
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
            throw new ReturnRefused(ScriptError(ScriptErrorKind.script,
                path ~ " is a log: no value of the record sets", null,
                format!"return its records: `logs(%s).records()`, or one of its properties: count(), timeKind()"(
                log.get.id.toInt)));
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
                throw refused(path ~ " is a Date, no value that can be returned: return its toISOString()");
            if (!run.classes.column.tryUnwrap(v).isNull || !run.classes.regex.tryUnwrap(v).isNull
                    || !run.classes.predicate.tryUnwrap(v).isNull)
                throw refused(path ~ " is a column, a pattern or a predicate, no value that can be returned: give it "
                    ~ "to set.where(...)");
            throw refused(path ~ " is no value that can be returned (of a Map or a Set return [...m])");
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
        JSPropertyEnum* found;
        uint count;
        if (JS_GetOwnPropertyNames(context.handle, &found, &count, v.raw, JS_GPN_STRING_MASK | JS_GPN_ENUM_ONLY) < 0)
            throw refused(path ~ " can't be read");
        scope (exit)
            JS_FreePropertyEnum(context.handle, found, count);
        hold(*run, count * string.sizeof);
        if (run.faults.failed)
            throw refused("stopped");
        string[] names;
        foreach (ref property; found[0 .. count])
        {
            size_t length;
            const text = JS_AtomToCStringLen(context.handle, &length, property.atom);
            if (text is null)
                throw refused(path ~ " can't be read");
            names ~= text[0 .. length].idup;
            JS_FreeCString(context.handle, text);
        }
        return names;
    }
}

// The class of a plain object of QuickJS (JS_CLASS_OBJECT)
private enum plainObject = 1;
