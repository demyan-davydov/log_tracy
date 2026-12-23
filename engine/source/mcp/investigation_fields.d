//! InvestigationFields: the fields of the investigations of a server (docs/stories/scripts.md, the plan of
//! investigations, stage 1), what the programs of run_script keep between their calls under `investigation.<name>`: one
//! store for every investigation of a server, so its limits (a number of fields and their bytes) are of the server. A
//! run commits all it wrote at once (commit), checked against the versions of the fields it read or wrote blind: a
//! field another run changed meanwhile refuses the whole commit, and so does a limit or an investigation let go;
//! nothing is dropped to make room. Each value is kept packed (ScriptResult.packed: an array or an object of plain
//! values as one node of JSON) and weighed so. Thread-safe, its lock a leaf; it knows no log (a program judges a set
//! against its log when it reads it).
module mcp.investigation_fields;

import log_script.script_result : ScriptResult;
public import log_script.script_investigation : InvestigationWrite; // what a run writes to a field: a value, or the field deleted
import mcp.investigation_id : InvestigationId;


//! A field kept
struct InvestigationField
{
    string name;
    ScriptResult value; //!< as it was written: one value or a structure, its arrays and objects of plain values packed
                        //!< (ScriptResult.packed)
    size_t bytes; //!< its weight: what the limit counts
    ulong version_; //!< a stamp of the store, new at each write
}

//! A field as a run sees it before it reads it: its name and its version
struct FieldVersion
{
    string name;
    ulong version_;
}

//! What a run commits: its writes, and the versions it saw of the fields it read or wrote (0: the field
//! was not there). A commit with any of them changed since is refused whole. A write not deleted is its value: the
//! writes of a run refused (InvestigationWrites.refused, no value read) are never committed (mcp/tools/run_script save)
struct FieldsCommit
{
    ulong[string] versions;
    InvestigationWrite[] writes;
}

//! What a commit came to
struct Committed
{
    bool ok;
    string why; //!< if not: in the words for the model
}

//! What closing an investigation let go
struct Released
{
    size_t fields;
    size_t bytes;
}

//! @brief The fields of the investigations of a server. Thread-safe
final class InvestigationFields
{
    import core.sync.mutex : Mutex;

    //! The most fields of a server and bytes of them, unless told otherwise (first guesses, to be tuned)
    enum size_t defaultFields = 100, defaultBytes = 64 << 20;

    private Mutex _lock;
    private InvestigationField[][InvestigationId] _fields; // of each investigation, in the order they were first written
    private bool[InvestigationId] _released;
    private size_t _count, _bytes;
    private ulong _stamp; // the last version given
    private size_t _maxFields, _maxBytes;

    this(size_t maxFields = defaultFields, size_t maxBytes = defaultBytes)
    {
        _lock = new Mutex;
        _maxFields = maxFields;
        _maxBytes = maxBytes;
    }

    //! @throws ToolError if `name` is not a name of a field (an identifier of JS: `investigation.errors`; an
    //!   investigation: checkInvestigationName)
    static void checkName(string name)
    {
        import mcp.tool_error : ToolError;

        if (const why = nameFault(name))
            throw new ToolError(why);
    }

    //! @returns why `name` is not a name of a field; null if it is one
    static string nameFault(string name)
    {
        import std.ascii : isAlpha, isAlphaNum;
        import std.format : format;
        import std.json : JSONValue;

        bool good = name.length >= 1 && name.length <= maxName && (name[0].isAlpha || name[0] == '_');
        foreach (c; name)
            good = good && (c.isAlphaNum || c == '_');
        return good ? null : format!("the name %s is not allowed: a letter or _, then letters, digits or _, "
            ~ "at most %s characters")(JSONValue(name).toString, maxName);
    }

    //! @returns the fields of `investigation` with their versions, in the order they were first written
    FieldVersion[] names(InvestigationId investigation)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        FieldVersion[] found;
        foreach (ref field; fieldsOf(investigation))
            found ~= FieldVersion(field.name, field.version_);
        return found;
    }

    //! @returns true and the field in `found` if `investigation` has one named `name`
    bool read(InvestigationId investigation, string name, out InvestigationField found)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        const at = indexOf(fieldsOf(investigation), name);
        if (at < 0)
            return false;
        found = fieldsOf(investigation)[at];
        return true;
    }

    //! @returns whether `investigation` was let go (release): closed
    bool closed(InvestigationId investigation)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return (investigation in _released) !is null;
    }

    //! @returns the fields of `investigation`, in the order they were first written
    InvestigationField[] list(InvestigationId investigation)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return fieldsOf(investigation).dup;
    }

    //! @brief Applies the writes of `commit` to `investigation` at once, if every version it saw is still the field's,
    //!   the
    //! investigation is not let go and the fields of the server fit their limits after them, or take no more than
    //! before; else changes nothing. Each value is kept packed (ScriptResult.packed: arrays and objects of plain values
    //! as JSON) and weighed so. Judged before the values of the engine are copied and again after: a big table takes a
    //! while to copy, outside the lock, and none is copied to be refused (packing writes JSON of plain values alone,
    //! sharing the others)
    Committed commit(InvestigationId investigation, FieldsCommit commit)
    {
        import std.format : format;

        bool[string] written;
        foreach (ref write; commit.writes)
            if (!write.deleted)
            {
                if (const why = nameFault(write.name))
                    return Committed(false, why);
                written[write.name] = true;
                // More names than the server keeps: past the limit, whatever the investigations have
                if (written.length > _maxFields)
                    return Committed(false, format!"the program writes %s fields, the server keeps at most %s: %s"(
                        written.length, _maxFields, makeRoom));
            }
        // Packed first (cheap: it copies no value of the engine), so that each is weighed as it will be kept
        auto writes = commit.writes.dup;
        foreach (ref write; writes)
            if (!write.deleted)
                write.value = write.value.packed;
        size_t[] weights;
        foreach (ref write; writes)
            weights ~= write.deleted ? 0 : write.value.bytes + write.name.length;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            if (const why = refusal(investigation, commit.versions, afterWrites(fieldsOf(investigation), writes, weights)))
                return Committed(false, why);
        }
        foreach (ref write; writes)
            if (!write.deleted)
                write.value = write.value.compacted;

        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto after = afterWrites(fieldsOf(investigation), writes, weights);
        if (const why = refusal(investigation, commit.versions, after)) // changed meanwhile
            return Committed(false, why);
        // Applied: a field written (its version 0) takes a new version, the others keep theirs
        size_t afterBytes;
        foreach (ref field; after)
        {
            if (field.version_ == 0)
                field.version_ = ++_stamp;
            afterBytes += field.bytes;
        }
        const own = fieldsOf(investigation);
        _count = _count - own.length + after.length;
        _bytes = _bytes - weightOf(own) + afterBytes;
        if (after.length)
            _fields[investigation] = after;
        else
            _fields.remove(investigation);
        return Committed(true);
    }

    // Why the fields `after` of `investigation` can't replace its own, the versions seen being `versions`; null if they
    // can. Under the lock
    private string refusal(InvestigationId investigation, const ulong[string] versions, const InvestigationField[] after)
    {
        if (investigation in _released)
            return "the investigation is closed";
        const own = fieldsOf(investigation);
        size_t[string] at;
        foreach (i, ref field; own)
            at[field.name] = i;
        foreach (name, seen; versions)
        {
            const found = name in at;
            if ((found is null ? 0 : own[*found].version_) != seen)
                return changedText(name);
        }
        const ownBytes = weightOf(own), afterBytes = weightOf(after);
        const count = _count - own.length + after.length, bytes = _bytes - ownBytes + afterBytes;
        if (count > _maxFields && after.length > own.length)
            return countText(count);
        if (bytes > _maxBytes && afterBytes > ownBytes)
            return bytesText(bytes);
        return null;
    }

    // What the fields `own` of an investigation come to after `writes`, of the weights `weights`, the last write of a
    // name winning: a field written has version 0, a field deleted and written again keeps its place
    private static InvestigationField[] afterWrites(const InvestigationField[] own, const InvestigationWrite[] writes, const size_t[] weights)
    {
        auto after = (cast(InvestigationField[]) own).dup;
        size_t[string] at;
        foreach (i, ref field; after)
            at[field.name] = i;
        bool[] gone = new bool[after.length];
        foreach (i, ref write; writes)
        {
            auto found = write.name in at;
            if (write.deleted)
            {
                if (found !is null)
                    gone[*found] = true;
                continue;
            }
            auto field = InvestigationField(write.name, cast() write.value, weights[i], 0);
            if (found !is null)
            {
                after[*found] = field;
                gone[*found] = false;
            }
            else
            {
                at[write.name] = after.length;
                after ~= field;
                gone ~= false;
            }
        }
        InvestigationField[] kept;
        foreach (i, ref field; after)
            if (!gone[i])
                kept ~= field;
        return kept;
    }

    // The bytes of `fields`
    private static size_t weightOf(const InvestigationField[] fields)
    {
        size_t bytes;
        foreach (ref field; fields)
            bytes += field.bytes;
        return bytes;
    }

    // The fields of `investigation`, under the lock
    private InvestigationField[] fieldsOf(InvestigationId investigation)
    {
        auto found = investigation in _fields;
        return found is null ? null : *found;
    }

    private static ptrdiff_t indexOf(const InvestigationField[] fields, string name)
    {
        foreach (i, ref field; fields)
            if (field.name == name)
                return i;
        return -1;
    }

    // Why a commit is refused: a field changed since the run saw it
    private static string changedText(string name)
    {
        import std.format : format;
        import std.json : JSONValue;

        return format!"field %s was changed by another run of this investigation since this one saw it: run again"(
            JSONValue(name).toString);
    }

    // ditto: too many fields
    private string countText(size_t count)
    {
        import std.format : format;

        return format!"the server would keep %s fields, at most %s: %s"(count, _maxFields, makeRoom);
    }

    // ditto: too many bytes
    private string bytesText(size_t bytes)
    {
        import mcp.log_texts : bytesText;
        import std.format : format;

        return format!"the fields would take %s of the %s there is room for: %s"(bytesText(bytes),
            bytesText(_maxBytes), makeRoom);
    }

    private enum makeRoom = "delete fields you don't need (`delete investigation.x`) or close investigations you are done with "
        ~ "(`close_investigation`); `list_investigations` shows their weight";

    //! @brief Lets every field of `investigation` go; a commit of it is refused from then on: the investigation is
    //!   closed
    //! @returns the fields let go and their bytes
    Released release(InvestigationId investigation)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        _released[investigation] = true;
        const own = fieldsOf(investigation);
        const released = Released(own.length, weightOf(own));
        _count -= released.fields;
        _bytes -= released.bytes;
        _fields.remove(investigation);
        return released;
    }

    //! @returns the bytes of the fields of all investigations
    size_t bytes()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _bytes;
    }

    //! @returns the number of fields of all investigations
    size_t count()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _count;
    }

    //! @returns the most bytes of fields it keeps
    size_t maxBytes() const
    {
        return _maxBytes;
    }
}

//! The most characters of the name of a field or an investigation
enum size_t maxName = 32;

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.caveats : Caveats;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.value : Datum, EngineValue = Value, Number, Scalar;
    import mcp.tool_testing : errorOf;
    import std.algorithm.searching : canFind;
    import std.sumtype : match;

    private ScriptResult setOf(uint log, immutable(uint)[] numbers, Caveats caveats = Caveats.init)
    {
        return ScriptResult.of(EngineValue(Datum(ComputedRecords(LogReading(LogRef(DocumentId(log), 1), 100),
            RecordNumbers.of(numbers))), caveats));
    }

    private ScriptResult numberOf(long n)
    {
        return ScriptResult.of(EngineValue(Datum(Scalar(Number(n)))));
    }

    private long numberIn(in InvestigationField field)
    {
        return field.value.value.value.match!((const Scalar s) => s.match!((const Number n) => n.value, _ => -1L),
            _ => -1L);
    }

    // A commit of writes alone, of fields the run saw as `versions`
    private FieldsCommit writing(InvestigationWrite[] writes, ulong[string] versions = null)
    {
        return FieldsCommit(versions, writes);
    }

    private InvestigationWrite put(string name, ScriptResult value)
    {
        return InvestigationWrite(name, false, value);
    }

    private InvestigationWrite drop(string name)
    {
        return InvestigationWrite(name, true);
    }

    // The version `name` has in `investigation`; 0: none
    private ulong versionOf(InvestigationFields fields, InvestigationId investigation, string name)
    {
        foreach (one; fields.names(investigation))
            if (one.name == name)
                return one.version_;
        return 0;
    }
}

@("InvestigationFields.commit: written fields are read back with their caveats, in the order first written, each with a version")
unittest
{
    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    const caveats = Caveats(null, true);
    assert(fields.commit(investigation, writing([put("errors", setOf(3, [4, 5, 9], caveats)), put("count", numberOf(7))])).ok);
    InvestigationField found;
    assert(fields.read(investigation, "errors", found) && found.name == "errors" && found.value.caveats == caveats
        && found.bytes > 0 && found.version_ > 0);
    assert(!fields.read(investigation, "other", found));
    const listed = fields.names(investigation);
    assert(listed.length == 2 && listed[0].name == "errors" && listed[1].name == "count"
        && listed[0].version_ > 0 && listed[1].version_ > 0);
    assert(fields.count == 2 && fields.bytes == fields.list(investigation)[0].bytes + fields.list(investigation)[1].bytes);

    const before = versionOf(fields, investigation, "count");
    assert(fields.commit(investigation, writing([put("count", numberOf(8))], ["count": before])).ok);
    assert(fields.read(investigation, "count", found) && numberIn(found) == 8 && found.version_ > before, "a new version");
    assert(fields.names(investigation)[1].name == "count", "keeps its place");
}

@("InvestigationFields.commit: more new fields than the server keeps are refused at once, nothing changed")
unittest
{
    import core.time : MonoTime, seconds;
    import std.conv : to;
    import std.format : format;

    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    InvestigationWrite[] many;
    foreach (i; 0 .. 100_000)
        many ~= put("f" ~ i.to!string, numberOf(i));
    const started = MonoTime.currTime;
    const refused = fields.commit(investigation, writing(many));
    assert(!refused.ok && refused.why.canFind(format!"at most %s"(InvestigationFields.defaultFields)) && fields.count == 0,
        refused.why);
    assert(MonoTime.currTime - started < 1.seconds, "no work for each pair of names");
}

@("InvestigationFields.commit: more new fields than the server keeps says how many the program writes")
unittest
{
    auto fields = new InvestigationFields(3);
    assert(fields.commit(InvestigationId(1), writing([put("a", numberOf(1)), put("b", numberOf(2))])).ok);
    const refused = fields.commit(InvestigationId(2), writing([put("c", numberOf(1)), put("d", numberOf(1)),
            put("e", numberOf(1)), put("f", numberOf(1))]));
    assert(!refused.ok && refused.why.canFind("writes 4 fields") && refused.why.canFind("the server keeps at most 3"), refused.why);
}

@("InvestigationFields.release: tells the fields and bytes it let go")
unittest
{
    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    fields.commit(investigation, writing([put("a", numberOf(1)), put("b", numberOf(2))]));
    const both = fields.bytes;
    const released = fields.release(investigation);
    assert(released.fields == 2 && released.bytes == both && fields.bytes == 0 && fields.count == 0);
}

@("InvestigationFields.commit: a field of a name not allowed refuses the whole commit")
unittest
{
    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    const refused = fields.commit(investigation, writing([put("good", numberOf(1)), put("not good", numberOf(2))]));
    assert(!refused.ok && refused.why.canFind(`"not good"`) && fields.count == 0, refused.why);
}

@("InvestigationFields.commit: a field deleted is gone and its weight given back; deleting one not there is no error")
unittest
{
    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    fields.commit(investigation, writing([put("a", numberOf(1)), put("b", numberOf(2))]));
    const both = fields.bytes;
    InvestigationField a;
    fields.read(investigation, "a", a);
    const weight = a.bytes;
    assert(fields.commit(investigation, writing([drop("a")], ["a": a.version_])).ok);
    assert(!fields.read(investigation, "a", a) && fields.bytes == both - weight && fields.count == 1);
    assert(fields.commit(investigation, writing([drop("never")], ["never": 0])).ok);
    assert(fields.names(investigation).length == 1);
}

@("InvestigationFields.commit: a field another run changed since it was read refuses the whole commit, nothing changed")
unittest
{
    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    fields.commit(investigation, writing([put("x", numberOf(1))]));
    const seen = versionOf(fields, investigation, "x"); // both runs read x
    assert(fields.commit(investigation, writing([put("x", numberOf(2))], ["x": seen])).ok, "the first run");
    const late = fields.commit(investigation, writing([put("x", numberOf(3)), put("y", numberOf(4))], ["x": seen]));
    assert(!late.ok && late.why.canFind(`"x"`) && late.why.canFind("again"), late.why);
    InvestigationField x;
    assert(fields.read(investigation, "x", x) && numberIn(x) == 2 && !fields.read(investigation, "y", x), "none of its writes");

    // read alone: its version checked as one written
    const now = versionOf(fields, investigation, "x");
    fields.commit(investigation, writing([put("x", numberOf(5))], ["x": now]));
    assert(!fields.commit(investigation, writing([put("z", numberOf(1))], ["x": now])).ok, "it read x, which changed");

    // deleted by another run
    const last = versionOf(fields, investigation, "x");
    fields.commit(investigation, writing([drop("x")], ["x": last]));
    assert(!fields.commit(investigation, writing([put("w", numberOf(1))], ["x": last])).ok, "x is gone since");
}

@("InvestigationFields.commit: runs of one investigation writing different fields both commit")
unittest
{
    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    fields.commit(investigation, writing([put("a", numberOf(1)), put("b", numberOf(1))]));
    const a = versionOf(fields, investigation, "a"), b = versionOf(fields, investigation, "b");
    assert(fields.commit(investigation, writing([put("a", numberOf(2))], ["a": a])).ok);
    assert(fields.commit(investigation, writing([put("b", numberOf(2))], ["b": b])).ok);
}

@("InvestigationFields.commit: a field written blind that another run made meanwhile refuses the commit")
unittest
{
    auto fields = new InvestigationFields;
    const investigation = InvestigationId(1);
    // both runs began with no field y (version 0)
    assert(fields.commit(investigation, writing([put("y", numberOf(1))], ["y": 0])).ok);
    const refused = fields.commit(investigation, writing([put("y", numberOf(2))], ["y": 0]));
    assert(!refused.ok && refused.why.canFind(`"y"`), refused.why);
    InvestigationField y;
    assert(fields.read(investigation, "y", y) && numberIn(y) == 1);
}

@("InvestigationFields.commit: past the number of fields of the server, refused whole and it says what to do")
unittest
{
    auto fields = new InvestigationFields(3);
    assert(fields.commit(InvestigationId(1), writing([put("a", numberOf(1)), put("b", numberOf(1))])).ok);
    const full = fields.commit(InvestigationId(2), writing([put("c", numberOf(1)), put("d", numberOf(1))]));
    assert(!full.ok && full.why.canFind("4 fields") && full.why.canFind("at most 3") && full.why.canFind("delete investigation.")
        && full.why.canFind("close_investigation") && full.why.canFind("list_investigations"), full.why);
    assert(fields.count == 2 && fields.names(InvestigationId(2)).length == 0);
    assert(fields.commit(InvestigationId(1), writing([put("a", numberOf(2))], ["a": versionOf(fields, InvestigationId(1), "a")])).ok,
        "a field written again takes no room for another");
    assert(fields.commit(InvestigationId(2), writing([put("c", numberOf(1))])).ok);
}

@("InvestigationFields.commit: past the bytes of the server, refused whole; deleting in the same commit makes room")
unittest
{
    uint[] many;
    foreach (i; 0 .. 1000)
        many ~= i * 2; // written out: 4000 bytes
    auto big = setOf(1, cast(immutable) many);
    auto fields = new InvestigationFields(100, 10_000);
    const investigation = InvestigationId(1);
    assert(fields.commit(investigation, writing([put("a", big), put("b", big)])).ok);
    const before = fields.bytes;
    const refused = fields.commit(investigation, writing([put("c", big), put("n", numberOf(1))]));
    assert(!refused.ok && refused.why.canFind("KB") && refused.why.canFind("delete investigation."), refused.why);
    assert(fields.bytes == before && fields.names(investigation).length == 2, "nothing written");
    assert(fields.bytes <= fields.maxBytes);
    assert(fields.commit(investigation, writing([drop("a"), put("c", big)], ["a": versionOf(fields, investigation, "a")])).ok,
        "the room of a field deleted counts");
}

@("InvestigationFields.commit: an array of plain values is kept packed and weighed so: one that fits only packed is kept")
unittest
{
    ScriptResult[] items;
    foreach (i; 0 .. 7)
        items ~= ScriptResult.objectOf(["first", "end"], [numberOf(i * 10), numberOf(i * 10 + 3)]);
    const selection = ScriptResult.arrayOf(items);
    assert(selection.bytes > 6 * 1024);
    auto fields = new InvestigationFields(100, 1024);
    const investigation = InvestigationId(1);
    const committed = fields.commit(investigation, writing([put("sel", cast() selection)]));
    assert(committed.ok, committed.why);
    InvestigationField kept;
    assert(fields.read(investigation, "sel", kept) && kept.value.kind == ScriptResult.Kind.packedArray);
    assert(kept.bytes == kept.value.bytes + "sel".length && kept.bytes < 1024 && fields.bytes == kept.bytes);
}

@("InvestigationFields.release: the fields of the investigation are let go, its commits refused; another investigation keeps its own")
unittest
{
    auto fields = new InvestigationFields;
    fields.commit(InvestigationId(1), writing([put("a", numberOf(1))]));
    fields.commit(InvestigationId(2), writing([put("a", numberOf(2))]));
    const of2 = fields.bytes - fields.list(InvestigationId(1))[0].bytes;
    fields.release(InvestigationId(1));
    InvestigationField a;
    assert(!fields.read(InvestigationId(1), "a", a) && fields.names(InvestigationId(1)).length == 0 && fields.bytes == of2
        && fields.count == 1);
    const late = fields.commit(InvestigationId(1), writing([put("b", numberOf(1))]));
    assert(!late.ok && late.why.canFind("closed"), late.why);
    assert(fields.count == 1, "no field of an investigation closed is left behind");
    assert(fields.read(InvestigationId(2), "a", a) && numberIn(a) == 2);
}

@("InvestigationFields: the fields of one investigation are not those of another")
unittest
{
    auto fields = new InvestigationFields;
    fields.commit(InvestigationId(1), writing([put("errors", numberOf(1))]));
    InvestigationField found;
    assert(!fields.read(InvestigationId(2), "errors", found) && fields.names(InvestigationId(2)).length == 0);
    assert(fields.commit(InvestigationId(2), writing([put("errors", numberOf(2))], ["errors": 0])).ok,
        "a name of one investigation is free in another");
}

@("InvestigationFields.commit: a cut of a bigger set weighs its own numbers, in an array of its own")
unittest
{
    auto fields = new InvestigationFields;
    const whole = ComputedRecords(LogReading(LogRef(DocumentId(3), 1), 100), RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]));
    const slice = ComputedRecords(whole.reading, whole.numbers.cut(2, 5));
    fields.commit(InvestigationId(1), writing([put("cut", ScriptResult.of(EngineValue(Datum(slice))))]));
    InvestigationField found;
    assert(fields.read(InvestigationId(1), "cut", found));
    const alone = ComputedRecords(whole.reading, RecordNumbers.of([2, 3, 4]));
    assert(found.bytes == alone.bytes + "cut".length, "as a set of these numbers alone, not of the whole");
    found.value.value.value.match!((const ComputedRecords r) {
        assert(r.numbers.array == [2, 3, 4] && r.numbers.array.ptr !is slice.numbers.array.ptr, "a copy of its own");
    }, (_) { assert(false); });
}

@("InvestigationFields.commit: a structure is weighed by all in it, a set in it in memory of its own")
unittest
{
    auto fields = new InvestigationFields;
    const whole = ComputedRecords(LogReading(LogRef(DocumentId(3), 1), 100), RecordNumbers.of([1, 2, 3, 4]));
    const slice = ComputedRecords(whole.reading, whole.numbers.cut(2, 4));
    auto structure = ScriptResult.objectOf(["name", "set"],
        [ScriptResult.of("a long enough name"), ScriptResult.of(EngineValue(Datum(slice)))]);
    assert(fields.commit(InvestigationId(1), writing([put("s", structure)])).ok);
    InvestigationField found;
    assert(fields.read(InvestigationId(1), "s", found) && found.bytes > slice.bytes + "a long enough name".length);
    assert(found.value.logs == [LogRef(DocumentId(3), 1)]);
    found.value.field("set").value.value.match!((const ComputedRecords r) {
        assert(r.numbers.array == [2, 3] && r.numbers.array.ptr !is slice.numbers.array.ptr);
    }, (_) { assert(false); });
}

@("InvestigationFields.checkName: a letter or _, then letters, digits and _, at most maxName")
unittest
{
    import std.array : replicate;

    foreach (good; ["a", "errors", "_x", "r1", "A_b_9", "a".replicate(maxName)])
        InvestigationFields.checkName(good);
    foreach (bad; ["", "1a", "a b", "a-b", "é", "a".replicate(maxName + 1), "a.b", "a\n"])
        assert(errorOf({ InvestigationFields.checkName(bad); }).canFind("name"), bad);
}
