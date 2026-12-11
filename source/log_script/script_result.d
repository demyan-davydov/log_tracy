//! What a program returns (docs/stories/lazy-engine.md, stage 7): any structure of arrays and
//! objects of JS, its leaves values of the engine (log_algebra/value), texts, booleans and logs (by the ids of their
//! documents: a field of a task keeps a log so). One
//! value returned alone is a structure of one leaf. It is what an answer shows, a field of a task keeps and
//! gives back read again: as it was, but a set kept with its query (follows), which a field read gives
//! with the records its query finds since.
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
        log, //!< a log (`log`): what a task holds, named by the id of its document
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
    string text;
    bool flag;
    string[] names; //!< object: of its fields, in order
    ScriptResult[] items; //!< array, object
    DocumentId log; //!< log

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

    //! @returns the field `name` of an object; null if it has none
    const(ScriptResult)* field(string name) const return
    {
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
        size_t total = ScriptResult.sizeof + text.length;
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

    //! @returns it with its values in memory of their own, to be kept (log_algebra/value, compacted)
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
        copy.names = names.dup;
        foreach (ref item; items)
            copy.items ~= item.compacted;
        return copy;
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
