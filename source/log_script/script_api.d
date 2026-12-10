//! What a program of the record sets calls: logs, col, re, text and the methods of their
//! values, each one a call of the engine through one adapter (guarded), and the state of a run
//! they share (ScriptRun). Their values are structs in the memory of QuickJS: a program makes
//! none but by these calls. The times, records and tables and the calls that give them are in
//! script_kinds; a log (logs(n)), its properties and its zone in script_logs; the sets of a set in script_sets; the
//! aggregates in script_tables.
//!
//! The run's state takes three more cares of its own: the memory of what its trees computed (TreeCache: counted
//! as the program's, dropped for what it holds), the logs let go before a wait (letLogsGo) and the queries of the
//! sets saved before, read again on their log as it is now (KeptQueries, keptNode).
module log_script.script_api;

import core.time : Duration;
import domain.document_id : DocumentId;
import log_algebra.caveats : Caveated, Caveats;
import log_algebra.clock : LogClock;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : badArgument, CoreError;
import log_algebra.log_ref : LogRef;
import log_algebra.log_source : Direction, LogSources, noLimit;
import log_algebra.tree_cache : NodeUses, TreeCache;
import log_algebra.record_node : caveatsOf, RecordNode;
import log_algebra.predicate : Predicate;
import log_algebra.table : Table;
import log_algebra.value : Moment, RecordRef;
import log_algebra.value : EngineValue = Value;
import log_script.script_result : ScriptResult;
import log_core.condition_values : ModelValue;
import log_core.rule_filter : Check;
import log_script.script_error : ScriptError, ScriptErrorKind, ScriptFaults, stoppedError;
import log_script.script_kinds : atMethod, firstBootTimeMethod, firstTimeUtcMethod, JsMoment, JsRecord, JsTable,
    JsSpans, JsWindows, lastBootTimeMethod, lastTimeUtcMethod, materializeMethod, record, recordToJsonMethod,
    refusedToJsonMethod, table, timeToJsonMethod, valueOfMethod;
import log_script.script_limits : ScriptLimits;
import log_script.script_sets : afterMethod, beforeMethod, differenceMethod, firstMethod, intersectionMethod,
    lastMethod, rankMethod, recordsMethod, snapshotMethod, timeRangeBootMsMethod, timeRangeMethod, unionMethod;
import log_script.script_spans : atDepthMethod, blocksMethod, containingMethod, duringMethod, durationsMethod,
    endsMethod, gapRunsMethod, orphansMethod, overlappingMethod, overLimitMethod, spansAtMethod, spansCountMethod,
    spansSliceMethod, spanWindowsMethod, startsMethod, unclosedMethod;
import log_script.script_stop : ScriptStop;
import log_script.script_tables : distinctMethod, extractMethod, groupByMethod, histogramMethod, sortByMethod,
    tableAtMethod, tableCountMethod, tableSliceMethod, topMessagesMethod;
import log_script.script_times : aroundMethod, clockOffsetsMethod, followedByMethod, notFollowedByMethod,
    notPrecededByMethod, precededByMethod, timeWindowFunction, windowsAtMethod, windowsCountMethod, withinMethod;
import log_script.script_logs : columnsMethod, firstRecordNumberMethod, growingMethod, JsLog, logCountMethod, logOf,
    loadingMethod, logRecordsMethod, logsFunction, openLogFunction, waitLoadedMethod, waitRecordsMethod, logToJsonMethod, notOfLogMethod, numberMethod, setLogMethod, setOnlyMethods,
    setTimeZoneMethod, timeKindMethod, timeZoneMethod;
import log_script.script_wait : waitFirstMethod;
import quickjs_ng;
import std.typecons : Nullable, Rebindable;
import utils.portable_regex : PortableRegex, RegexNode = Node;

//! The name of the error a wrong argument is thrown to the program with
package enum badArgumentName = "BadArgument";

//! What a program has computed so far
package struct ScriptTally
{
    Caveats caveats; //!< of everything it got a plain number of
    size_t bytes; //!< of what was made for it outside the memory of JS: sets, predicates, strings
}

//! The classes of the values of a program
package struct ScriptClasses
{
    JSClass!JsRecords records;
    JSClass!JsColumn column;
    JSClass!JsRegex regex;
    JSClass!JsPredicate predicate;
    JSClass!JsMoment moment;
    JSClass!JsRecord record;
    JSClass!JsTable table;
    JSClass!JsWindows windows;
    JSClass!JsSpans spans;
    JSClass!JsLog log;
}

//! One run of a program, on the stack of its thread: what its calls share
package struct ScriptRun
{
    LogSources logs;
    ScriptStop stop;
    ScriptLimits limits;
    ScriptFaults faults;
    ScriptTally tally;
    ScriptClasses classes;
    TreeCache cache; //!< what the run has computed of its sets
    //! how many nodes each node of the sets the program made is built on (records): past the waits, which replace
    //! `cache`, given each one
    NodeUses uses;
    private size_t _cacheHeld; // of the bytes of `cache`, counted in the memory of the program
    private size_t _cacheKept; // of those, of the numbers snapshot() made sets of: they live on past the cache
    ScriptResult delegate(string name) saved; //!< the value kept under a name (ScriptHost.saved); may be null
    void delegate(DocumentId log, Nullable!int minutes) zoneGiven; //!< keeps a zone given (ScriptHost.zoneGiven); may be null
    DocumentId delegate(string path) openLog; //!< opens a log (ScriptHost.openLog); may be null
    bool delegate(DocumentId log) loading; //!< whether it still loads (ScriptHost.loading); may be null
    bool delegate(DocumentId log, Nullable!size_t records, Duration timeout) waitLog; //!< ScriptHost.waitLog; may be null
    KeptQueries queries; //!< the sets kept as queries the run read (saved)
    //! the trees of the first or last time since boot of a set (script_kinds.bootEdge), by the set and the column and
    //! the end: built and counted in `uses` once a set, however often a program asks
    Rebindable!(const RecordNode)[string][const(RecordNode)] bootEdges;
}

//! The sets kept as queries a run read by saved(name), each read once: a memo both ways between a query kept (by
//! identity: two saved() of one name give one) and the set of the run it was read as. A query cut by a slice is
//! read as itself: its set is the query, and queryOf gives it back for itself. A set the run returns is kept with the
//! queries it is built on (queryOf), not with their sets of this run
package struct KeptQueries
{
    //! The steps reading a query adds to it (a union with its numbers kept and the start of what came since):
    //! a set of a run that read one may be as much deeper than run.limits.setDepth
    enum steps = 2;

    private Rebindable!(const RecordNode)[const(RecordNode)] _sets; // by the query kept
    private Rebindable!(const RecordNode)[const(RecordNode)] _queries; // by the set of the run

    //! @returns the set of this run the query kept `query` was read as; null if it was not read yet
    const(RecordNode) setOf(const RecordNode query)
    {
        auto found = query in _sets;
        return found is null ? null : found.get;
    }

    //! Notes `set`, the set of this run the query kept `query` is read as
    void note(const RecordNode query, const RecordNode set)
    {
        _sets[query] = set;
        _queries[set] = query;
    }

    //! @returns the query kept the set `node` of this run stands for; null if it stands for none
    const(RecordNode) queryOf(const RecordNode node) const
    {
        auto found = node in _queries;
        return found is null ? null : found.get;
    }

    //! @returns whether the run read any
    bool any() const
    {
        return _sets.length > 0;
    }
}

//! A record set of a program: described, run when a value of it is asked for (force)
package struct JsRecords
{
    const(RecordNode) node;
}

//! A column named: col(id)
package struct JsColumn
{
    string id;
}

//! A regular expression of the portable dialect: re(pattern, flags)
package struct JsRegex
{
    PortableRegex regex;
}

//! A predicate and its size, kept within the limits
package struct JsPredicate
{
    Predicate predicate;
    size_t nodes;
    size_t depth;
}

//! @brief Gives `context` the calls of a program of the run `run`, which must outlive it
package void install(ref Context context, ref ScriptRun run) @system
{
    JS_SetContextOpaque(context.handle, &run);
    run.classes.records = context.defineClass!JsRecords("RecordSet")
        .method!whereMethod("where").method!countMethod("count").method!sliceMethod("slice")
        .method!firstTimeUtcMethod("firstTimeUtc").method!lastTimeUtcMethod("lastTimeUtc")
        .method!firstBootTimeMethod("firstBootTimeMs").method!lastBootTimeMethod("lastBootTimeMs")
        .method!atMethod("at").method!materializeMethod("materialize")
        .method!setLogMethod("log").method!firstMethod("first").method!lastMethod("last").method!unionMethod("union")
        .method!intersectionMethod("intersection").method!differenceMethod("difference")
        .method!afterMethod("after").method!beforeMethod("before").method!recordsMethod("records")
        .method!rankMethod("rank").method!snapshotMethod("snapshot").method!timeRangeMethod("timeRange")
        .method!timeRangeBootMsMethod("timeRangeBootMs").method!groupByMethod("groupBy")
        .method!distinctMethod("distinct").method!topMessagesMethod("topMessages")
        .method!extractMethod("extract").method!histogramMethod("histogram").method!aroundMethod("around")
        .method!withinMethod("within").method!precededByMethod("precededBy").method!followedByMethod("followedBy")
        .method!notPrecededByMethod("notPrecededBy").method!notFollowedByMethod("notFollowedBy")
        .method!clockOffsetsMethod("clockOffsets").method!blocksMethod("blocks").method!gapRunsMethod("gapRuns")
        .method!waitFirstMethod("waitFirst")
        .method!(refusedToJsonMethod!JsRecords)("toJSON").build();
    auto log = context.defineClass!JsLog("Log");
    log.method!logRecordsMethod("records").method!numberMethod("number").method!logCountMethod("count")
        .method!growingMethod("growing").method!firstRecordNumberMethod("firstRecordNumber")
        .method!columnsMethod("columns").method!timeKindMethod("timeKind").method!setTimeZoneMethod("setTimeZone")
        .method!timeZoneMethod("timeZone").method!logToJsonMethod("toJSON")
        .method!loadingMethod("loading").method!waitLoadedMethod("waitLoaded")
        .method!waitRecordsMethod("waitRecords");
    static foreach (op; setOnlyMethods)
        log.method!(notOfLogMethod!op)(op);
    run.classes.log = log.build();
    run.classes.moment = context.defineClass!JsMoment("Time").method!valueOfMethod("valueOf")
        .method!timeToJsonMethod("toJSON").build();
    run.classes.record = context.defineClass!JsRecord("Record").method!recordToJsonMethod("toJSON").build();
    run.classes.windows = context.defineClass!JsWindows("TimeWindows").method!windowsCountMethod("count")
        .method!windowsAtMethod("at").method!(refusedToJsonMethod!JsWindows)("toJSON").build();
    run.classes.spans = context.defineClass!JsSpans("SpanSet").method!spansCountMethod("count")
        .method!spansAtMethod("at").method!spansSliceMethod("slice").method!unclosedMethod("unclosed")
        .method!orphansMethod("orphans").method!overLimitMethod("overLimit").method!atDepthMethod("atDepth")
        .method!startsMethod("starts").method!endsMethod("ends").method!durationsMethod("durations")
        .method!overlappingMethod("overlapping").method!containingMethod("containing").method!duringMethod("during")
        .method!spanWindowsMethod("windows").method!(refusedToJsonMethod!JsSpans)("toJSON").build();
    run.classes.table = context.defineClass!JsTable("Table").method!tableSliceMethod("slice")
        .method!tableCountMethod("count").method!tableAtMethod("at").method!sortByMethod("sortBy")
        .method!(refusedToJsonMethod!JsTable)("toJSON").build();
    run.classes.column = context.defineClass!JsColumn("Column")
        .method!eqMethod("eq").method!containsMethod("contains").method!rangeMethod("range")
        .method!matchesMethod("matches").build();
    run.classes.regex = context.defineClass!JsRegex("Regex").build();
    run.classes.predicate = context.defineClass!JsPredicate("Predicate")
        .method!andMethod("and").method!orMethod("or").method!notMethod("not").build();
    context.setGlobalFunction!logsFunction("logs");
    context.setGlobalFunction!openLogFunction("openLog");
    context.setGlobalFunction!colFunction("col");
    context.setGlobalFunction!reFunction("re");
    context.setGlobalFunction!textFunction("text");
    context.setGlobalFunction!savedFunction("saved");
    context.setGlobalFunction!isTimeComparableFunction("isTimeComparable");
    context.setGlobalFunction!timeWindowFunction("timeWindow");
}

// Every call of a program goes through here, its errors named by it. A wrong argument is an
// error the program may catch. Anything else (the stop of the run, a log closed, a fault) is kept as the end of the
// run, thrown past every catch, and every later call refuses
package Value guarded(ref Context context, string op, scope Value delegate(ref ScriptRun run) call)
{
    import log_algebra.core_error : CoreErrorKind, coreErrorOf;

    auto run = cast(ScriptRun*) JS_GetContextOpaque(context.handle);
    if (!run.faults.failed && run.stop.requested)
        run.faults.latch(stoppedError(run.stop, op));
    if (run.faults.failed)
        return halted(context, run.faults.fault.message);
    try
    {
        auto result = call(*run);
        if (run.stop.requested)
            run.faults.latch(stoppedError(run.stop, op));
        return run.faults.failed ? halted(context, run.faults.fault.message) : result;
    }
    catch (JSException e) // of JS itself, called back by a conversion
        throw e;
    catch (Exception e)
    {
        auto error = coreErrorOf(e, op);
        error.where = op; // the call of the program, not the operation of the engine it made
        if (error.kind == CoreErrorKind.badArgument)
            return refused(context, error);
        run.faults.latch(error, run.stop);
        return halted(context, run.faults.fault.message);
    }
}

// A wrong argument thrown to the program: an Error of its own name that says the operation
// (where) and the hint
private Value refused(ref Context context, in CoreError error)
{
    auto result = context.throwError(error.message);
    auto thrown = context.takeExceptionValue();
    thrown["name"] = badArgumentName;
    thrown["where"] = error.where;
    thrown["hint"] = error.hint;
    JS_Throw(context.handle, JS_DupValue(context.handle, thrown.raw));
    return result;
}

// An error no catch of the program takes
private Value halted(ref Context context, string message)
{
    auto thrown = context.throwError(message);
    JSValue error = JS_GetException(context.handle);
    JS_SetUncatchableError(context.handle, error);
    JS_Throw(context.handle, error);
    // A promise would reject with it and go on: the next check of the interrupt ends that
    JS_RequestInterruptPoll(context.handle);
    return thrown;
}

// Whether times of two logs, each named by its number or by a set of it, can be compared:
// those of one log always; of two, if both are UTC (log_algebra/clock aligned)
private Value isTimeComparableFunction(Context context, Value, scope Value[] args)
{
    import log_algebra.clock : aligned;
    import log_algebra.log_ref : LogRef;

    return guarded(context, "isTimeComparable", (ref ScriptRun run) {
        enum op = "isTimeComparable", usage = "isTimeComparable(1, 2), of logs or of sets: isTimeComparable(a, b)";
        if (args.length != 2)
            throw badArgument(op, "it takes two logs", usage);
        LogRef[2] logs;
        LogClock[2] clocks;
        foreach (i; 0 .. 2)
        {
            auto set = run.classes.records.tryUnwrap(args[i]);
            auto log = run.classes.log.tryUnwrap(args[i]);
            const id = !set.isNull ? set.get.node.log.log : !log.isNull ? log.get.id
                : logOf(args[i], op, usage);
            logs[i] = LogRef(id, 0);
            clocks[i] = run.logs.outline(id, op).clock; // the clock now: a set keeps none
        }
        return context.make(aligned(logs[0], clocks[0], logs[1], clocks[1]));
    });
}

private Value colFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "col", (ref ScriptRun run) {
        const id = stringOf(run, args, 0, 1, "col", `col("tag")`);
        if (id.length == 0)
            throw badArgument("col", "the id of a column is empty", `col("tag"); text(re(...)) for the text`);
        return run.classes.column.wrap(context, JsColumn(id));
    });
}

private Value reFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "re", (ref ScriptRun run) {
        const pattern = stringOf(run, args, 0, args.length == 2 ? 2 : 1, "re", `re("time(out)?", "i")`);
        const flags = args.length == 2 ? stringOf(run, args, 1, 2, "re", `re("timeout", "i")`) : "";
        auto regex = PortableRegex.parse(pattern, flags);
        hold(run, pattern.length * RegexNode.sizeof); // its tree, roughly
        return run.classes.regex.wrap(context, JsRegex(regex));
    });
}

private Value textFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "text", (ref ScriptRun run) {
        return predicate(context, run, JsPredicate(Predicate.matching(null, regexOf(run, args, "text")), 1, 1), "text");
    });
}

// The value kept under a name, as this run reads it: a structure of arrays and objects as it was
// returned, each set and record in it from the log it is of now (rebound), numbers, times, tables of
// values, windows and texts as they were
private Value savedFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "saved", (ref ScriptRun run) {
        const name = stringOf(run, args, 0, 1, "saved", `saved("errors")`);
        if (run.saved is null)
            throw badArgument("saved", "no value is kept: this run has none to read", `saved("name") reads what was kept as name`);
        const kept = run.saved(name);
        return keptNode(context, run, kept);
    });
}

// A node of a kept structure as a value of this run
private Value keptNode(ref Context context, ref ScriptRun run, ref const ScriptResult node)
{
    import quickjs_ng;

    if (run.faults.failed || run.stop.requested)
        return context.make(null); // the run ends by its fault
    // Those of a string, true or false, an array and an object; a value of the engine carries its own
    if (node.kind != ScriptResult.Kind.value)
        run.tally.caveats = run.tally.caveats.join(node.value.caveats);
    final switch (node.kind)
    {
    case ScriptResult.Kind.value:
        if (node.follows)
            return keptQuery(context, run, node);
        return keptValue(context, run, node.value);
    case ScriptResult.Kind.text:
        return context.make(node.text);
    case ScriptResult.Kind.flag:
        return context.make(cast(bool) node.flag);
    case ScriptResult.Kind.array:
        auto array = context.newArray();
        foreach (i, ref item; node.items)
            array[i] = keptNode(context, run, item);
        return array;
    case ScriptResult.Kind.object:
        auto object = context.newObject();
        foreach (i, ref item; node.items)
        {
            auto value = keptNode(context, run, item);
            // Defined, not set: a field named __proto__ is a field
            const name = node.names[i];
            const atom = JS_NewAtomLen(context.handle, name.ptr, name.length);
            if (atom == 0)
                throw internalError();
            scope (exit)
                JS_FreeAtom(context.handle, atom);
            JS_DefinePropertyValue(context.handle, object.raw, atom, JS_DupValue(context.handle, value.raw),
                JS_PROP_C_W_E);
        }
        return object;
    }
}

private Exception internalError()
{
    import log_algebra.core_error : internalFault;

    return internalFault("saved", "no memory for the name of a field");
}

// A set kept with its query, as a set of this run: the records kept, as the log is now, and those of the query written
// since; a query cut by a slice is found anew (positions move as the log grows). One set for the run however many
// times it is read
private Value keptQuery(ref Context context, ref ScriptRun run, ref const ScriptResult kept)
{
    import log_algebra.operations : rebound;
    import std.sumtype : match;

    const query = kept.query.get;
    if (auto made = run.queries.setOf(query))
        return records(context, run, made);
    const set = kept.value.value.match!((const ComputedRecords s) => s, (_) => ComputedRecords.init);
    // its log as it was: a log read anew since is an error, as for a set kept as a list. The caveats
    // kept are of all its program asked: the query gives its own, of the records it reads now
    auto now = rebound(run.logs, Caveated!ComputedRecords(set, Caveats.init), "saved");
    Rebindable!(const RecordNode) node = query; // a query cut by a slice is found anew as it is
    if (!query.sliced)
    {
        // decided by the query: what came since is read. Its numbers are of the values kept, not made for the run:
        // a set of the run copies them (computed whole: records) and is held then
        now.caveats.undecided = false;
        node = RecordNode.unite(RecordNode.of(now.value, now.caveats),
            RecordNode.tailOf(query, set.reading.snapshot));
    }
    run.queries.note(query, node);
    return records(context, run, node);
}

// A value of the engine kept, as a value of this run
private Value keptValue(ref Context context, ref ScriptRun run, ref const EngineValue stored)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.operations : rebound, reboundRecord;
    import log_algebra.spans : SpanSet;
    import log_algebra.time_windows : TimeWindows;
    import log_algebra.table : NoValue;
    import log_algebra.value : Number, Real, Scalar;
    import log_script.script_kinds : spans;
    import std.sumtype : match;

    return stored.value.match!(
        (const ComputedRecords set) => records(context, run, rebound(run.logs,
            Caveated!ComputedRecords(set, stored.caveats), "saved")),
        (const Scalar scalar) => scalar.match!((const Number n) => plain(context, run, cast(double) n.value,
            stored.caveats), (const Real r) => plain(context, run, r.value, stored.caveats),
            (const Moment m) => run.classes.moment.wrap(context, JsMoment(Caveated!Moment(m, stored.caveats))),
            (const RecordRef r) => record(context, run, reboundRecord(run.logs,
                Caveated!RecordRef(r, stored.caveats), "saved")),
            (const NoValue _) => plainNull(context, run, stored.caveats),
            (_) => context.make(null)),
        (const Table t) => table(context, run, rebound(run.logs, Caveated!Table(t, stored.caveats), "saved")),
        (const SpanSet s) => spans(context, run, rebound(run.logs, Caveated!SpanSet(s, stored.caveats), "saved")),
        (const TimeWindows w) => run.classes.windows.wrap(context, JsWindows(Caveated!TimeWindows(w, stored.caveats))));
}

private Value sliceMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "slice", (ref ScriptRun run) {
        enum usage = "set.slice(20, 20): the records from position 20, 20 of them";
        if (args.length != 2)
            throw badArgument("slice", "it takes an offset and a limit", usage);
        return records(context, run, RecordNode.slice(self.node, position(args[0], "slice", "an offset", usage),
            position(args[1], "slice", "a limit", usage)));
    });
}

// The options `v` of a call of `op`, an object (not an array) of the fields `names` ("{column}")
package ref Value optionsOf(return ref Value v, string names, string op, string usage)
{
    if (!v.isObject || v.isArray)
        throw badArgument(op, "the options are an object: " ~ names, usage);
    return v;
}

// The option `name` of the object of options `options`: true or false, false if left out
package bool flagOf(ref Value options, string name, string op, string usage)
{
    auto given = options[name];
    if (given.isUndefined)
        return false;
    if (!given.isBool)
        throw badArgument(op, name ~ " is true or false", usage);
    return given.to!bool;
}

// A position or a count of an argument: a whole number from 0
package size_t position(ref Value v, string op, string what, string usage)
{
    import std.math : floor;

    if (v.isNumber)
    {
        const number = v.to!double;
        if (number >= 0 && number <= 2.0 ^^ 53 && number == floor(number))
            return cast(size_t) number;
    }
    throw badArgument(op, what ~ " is a whole number from 0", usage);
}

// A plain number of JS for the program, its caveats kept by the run
package Value plain(ref Context context, ref ScriptRun run, double number, const Caveats caveats)
{
    run.tally.caveats = run.tally.caveats.join(caveats);
    return context.make(number);
}

// null for the program, the caveats of what has no value kept by the run
package Value plainNull(ref Context context, ref ScriptRun run, const Caveats caveats)
{
    run.tally.caveats = run.tally.caveats.join(caveats);
    return context.make(null);
}

private Value whereMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "where", (ref ScriptRun run) {
        auto of = predicateOf(run, args, "where");
        checkPredicate(run, self.node, of.get.predicate, "where");
        return records(context, run, RecordNode.where(self.node, of.get.predicate));
    });
}

private Value countMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "count", (ref ScriptRun run) {
        const found = counted(run, self.node, "count");
        return plain(context, run, cast(double) found.value, found.caveats);
    });
}

private Value eqMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "eq", (ref ScriptRun run) => checked(context, run, self.id, Check.Equals, args, "eq"));
}

private Value containsMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "contains",
        (ref ScriptRun run) => checked(context, run, self.id, Check.Contains, args, "contains"));
}

private Value rangeMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "range", (ref ScriptRun run) {
        if (args.length != 2)
            throw badArgument("range", "a range has two bounds", `col("level").range("error", "warn")`);
        const p = Predicate.range(self.id, valueOf(run, args[0], "range"), valueOf(run, args[1], "range"));
        return predicate(context, run, JsPredicate(p, 1, 1), "range");
    });
}

private Value matchesMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "matches", (ref ScriptRun run) {
        const p = Predicate.matching(self.id, regexOf(run, args, "matches"));
        return predicate(context, run, JsPredicate(p, 1, 1), "matches");
    });
}

private Value andMethod(Context context, ref JsPredicate self, scope Value[] args)
{
    return guarded(context, "and", (ref ScriptRun run) => joined!(Predicate.allOf)(context, run, self, args, "and"));
}

private Value orMethod(Context context, ref JsPredicate self, scope Value[] args)
{
    return guarded(context, "or", (ref ScriptRun run) => joined!(Predicate.anyOf)(context, run, self, args, "or"));
}

private Value notMethod(Context context, ref JsPredicate self, scope Value[] args)
{
    return guarded(context, "not", (ref ScriptRun run) => predicate(context, run,
        JsPredicate(Predicate.not(self.predicate), self.nodes + 1, self.depth + 1), "not"));
}

// Counts `bytes` made for the program outside the memory of JS; past the limit the run ends
package void hold(ref ScriptRun run, size_t bytes)
{
    run.tally.bytes += bytes;
    if (run.tally.bytes > run.limits.valueBytes)
        run.faults.latch(ScriptError(ScriptErrorKind.memory, "the values of the program took too much memory", null,
            "narrow the sets: filter before, keep fewer of them"));
}

// The clock the log `log` is read by now: a set keeps none
package LogClock clockNow(ref ScriptRun run, const LogRef log)
{
    return run.logs.outline(log.log, "clock").clock;
}

// Refuses a predicate the log of `node` can't take, where it is written: the tree is run later
package void checkPredicate(ref ScriptRun run, const RecordNode node, const Predicate p, string op)
{
    import log_algebra.predicate : compile;

    compile(p, run.logs.outline(node.log.log, op).columns, op);
}

//! @returns the records of the set `node`, all of them, computed now (kept for the run), with their caveats. `node`
//! is a value of the program (records()), or the caller counts it in run.uses first: force counts nothing
package Caveated!ComputedRecords force(ref ScriptRun run, const RecordNode node, string op)
{
    auto source = run.logs.of(node.log.log, op);
    allowCache(run);
    const found = source.scanTree(node, run.cache, noLimit, Direction.forward, op);
    settleCache(run, node);
    return Caveated!ComputedRecords(found, caveatsOf(node, found.reading));
}

//! @returns how many records the set `node` has, with its caveats. Their numbers are kept for what is asked next, as
//!   long as the memory of the program has room for them; past it they are only counted
package Caveated!size_t counted(ref ScriptRun run, const RecordNode node, string op)
{
    auto source = run.logs.of(node.log.log, op);
    const used = usedBy(run) + ComputedRecords.sizeof;
    const room = used < run.limits.valueBytes ? (run.limits.valueBytes - used) / uint.sizeof : 0;
    allowCache(run);
    const found = source.scanTree(node, run.cache, room < noLimit - 1 ? room + 1 : noLimit, Direction.forward, op);
    settleCache(run, node);
    if (found.numbers.length <= room)
        return Caveated!size_t(found.numbers.length, caveatsOf(node, found.reading));
    allowCache(run);
    const all = source.countTree(node, run.cache, op);
    settleCache(run, node);
    return Caveated!size_t(all.count, caveatsOf(node, all.reading));
}

//! @returns the record of the set `node` at the position `k`, none past its end: the scan stops at it
package Caveated!(Nullable!RecordRef) recordAt(ref ScriptRun run, const RecordNode node, size_t k, string op)
{
    auto source = run.logs.of(node.log.log, op);
    allowCache(run);
    const found = source.scanTree(node, run.cache, k + 1, Direction.forward, op);
    settleCache(run, node);
    Nullable!RecordRef record;
    if (k < found.numbers.length)
        record = RecordRef(found.reading.log, found.numbers.at(k));
    return Caveated!(Nullable!RecordRef)(record, caveatsOf(node, found.reading));
}

//! @brief Before a wait: the logs are let go (LogSources.release) and what was computed of their sets is
//! dropped, so the program sees them as they are after it. The memory of what is dropped is given back,
//! but for the numbers sets of the program were made of (keepNumbers)
package void letLogsGo(ref ScriptRun run)
{
    import std.algorithm.comparison : min;

    run.logs.release();
    run.cache = freshCache(run);
    run.tally.bytes -= run._cacheHeld - min(run._cacheKept, run._cacheHeld);
    run._cacheHeld = 0;
    run._cacheKept = 0;
}

//! @returns a new, empty cache for the trees `run` asks of, over the uses its values count
package TreeCache freshCache(ref ScriptRun run) => new TreeCache(run.uses);

//! @brief Notes that a set of the program is made of the numbers computed of `node` (set.snapshot())
package void keepNumbers(ref ScriptRun run, const RecordNode node)
{
    run._cacheKept += run.cache.lend(node);
}

// The memory of the program the room of its cache is reckoned from: what is counted (tally) and what the cache took
// since it was counted (`unheld`: a question that threw before settleCache), but the sets kept for asking again it may
// drop (`sheddable`, of the bytes of the cache)
private size_t usedBy(size_t tally, size_t unheld, size_t sheddable) pure nothrow @nogc
{
    const used = tally + unheld;
    return used > sheddable ? used - sheddable : 0;
}

// usedBy of `run` now
private size_t usedBy(ref ScriptRun run) => usedBy(run.tally.bytes, run.cache.bytes - run._cacheHeld,
    run.cache.sheddable());

// Tells the cache of the run what is left of the memory of the program, before a set is computed: the sets it keeps
// for asking again count as room, settleCache drops them for what is kept now
private void allowCache(ref ScriptRun run)
{
    const most = run.limits.valueBytes, used = usedBy(run);
    run.cache.allow(used < most ? most - used : 0);
}

// Counts the memory of the sets the run keeps since the last time. Past the memory of the program the sets kept
// for asking again are dropped first, but that of `asked`: the program fails only for what it holds
private void settleCache(ref ScriptRun run, const RecordNode asked)
{
    const most = run.limits.valueBytes, grown = run.cache.bytes - run._cacheHeld;
    if (run.tally.bytes + grown > most)
        run.cache.shed(run.tally.bytes + grown - most, asked);
    if (run.cache.bytes >= run._cacheHeld)
        hold(run, run.cache.bytes - run._cacheHeld);
    else
        run.tally.bytes -= run._cacheHeld - run.cache.bytes;
    run._cacheHeld = run.cache.bytes;
}

// The set `node` as a value of the program, if it is not built of too many steps
package Value records(ref Context context, ref ScriptRun run, const RecordNode node)
{
    if (node.depth > run.limits.setDepth + (run.queries.any ? KeptQueries.steps : 0))
        throw badArgument("records", "the set is built of too many steps",
            "fix it into a set on the way: s = s.snapshot()");
    hold(run, __traits(classInstanceSize, RecordNode));
    run.uses.count(node);
    return run.classes.records.wrap(context, JsRecords(node));
}

// The computed set `set` as a value of the program, its memory counted
package Value records(ref Context context, ref ScriptRun run, Caveated!ComputedRecords set)
{
    hold(run, set.value.numbers.bytes);
    return records(context, run, RecordNode.of(set.value, set.caveats));
}

// The predicate `p` as a value of the program, if within the limits
private Value predicate(ref Context context, ref ScriptRun run, JsPredicate p, string op)
{
    if (p.nodes > run.limits.predicateNodes || p.depth > run.limits.predicateDepth)
        throw badArgument(op, "the predicate is too large",
            "join fewer conditions: one regular expression can take alternatives");
    hold(run, Predicate.sizeof);
    return run.classes.predicate.wrap(context, p);
}

private Value joined(alias join)(ref Context context, ref ScriptRun run, ref JsPredicate self, scope Value[] args,
    string op)
{
    auto other = predicateOf(run, args, op);
    const deeper = self.depth > other.get.depth ? self.depth : other.get.depth;
    return predicate(context, run, JsPredicate(join(self.predicate, other.get.predicate),
        self.nodes + other.get.nodes + 1, deeper + 1), op);
}

// eq and contains: a value, and {ignoreCase: true} after it
private Value checked(ref Context context, ref ScriptRun run, string column, Check check, scope Value[] args,
    string op)
{
    const usage = `col("tag").` ~ op ~ `("net", {ignoreCase: true})`;
    if (args.length < 1 || args.length > 2)
        throw badArgument(op, "it takes a value and may take options", usage);
    if (args.length == 2)
        optionsOf(args[1], "{ignoreCase}", op, usage);
    const ignoreCase = args.length == 2 && args[1]["ignoreCase"].to!bool;
    const p = Predicate.condition(column, check, valueOf(run, args[0], op), ignoreCase);
    return predicate(context, run, JsPredicate(p, 1, 1), op);
}

// A value of a condition as a model writes it
private ModelValue valueOf(ref ScriptRun run, ref Value v, string op)
{
    import std.conv : to;

    if (v.isString)
        return ModelValue(textOf(run, v, op));
    if (v.isNumber)
    {
        const number = v.to!double;
        if (number >= -(2.0 ^^ 53) && number <= 2.0 ^^ 53 && number == cast(long) number)
            return ModelValue((cast(long) number).to!string, true, cast(long) number);
        return ModelValue(number.to!string);
    }
    throw badArgument(op, "a value of a condition is a string or a number");
}

// The string at `at` of a call of `count` arguments
package string stringOf(ref ScriptRun run, scope Value[] args, size_t at, size_t count, string op, string usage)
{
    if (args.length != count || !args[at].isString)
        throw badArgument(op, "it takes strings", usage);
    return textOf(run, args[at], op);
}

// A copy of the string `v` of an argument, its length checked before it is copied, its memory counted
package string textOf(ref ScriptRun run, ref Value v, string op)
{
    import std.format : format;

    auto bytes = v.toUTF8(); // in the memory of JS
    if (bytes.length > run.limits.stringBytes)
        throw badArgument(op, format!"the string is too long: at most %s bytes"(run.limits.stringBytes));
    hold(run, bytes.length);
    return bytes.idup;
}

private PortableRegex regexOf(ref ScriptRun run, scope Value[] args, string op)
{
    if (args.length == 1)
    {
        auto found = run.classes.regex.tryUnwrap(args[0]);
        if (!found.isNull)
            return found.get.regex;
    }
    throw badArgument(op, "it takes a regular expression", `re("pattern", "i")`);
}

private auto predicateOf(ref ScriptRun run, scope Value[] args, string op)
{
    if (args.length == 1)
    {
        auto found = run.classes.predicate.tryUnwrap(args[0]);
        if (!found.isNull)
            return found;
    }
    throw badArgument(op, "it takes a predicate", `col("tag").eq("net"), text(re("timeout"))`);
}

version (unittest)
{
    import log_script.script_run;
    import log_script.script_stop : ScriptStop;
    import core.time : seconds;
    import std.algorithm.searching : canFind;
}

@("logs: a log by its number: its count and its records")
unittest
{
    assert(numberOf(run("return logs(1).count();")) == 4);
    assert(recordsOf(run("return logs(1).records();")) == [0, 1, 2, 3]);
}

@("where: conditions of a column")
unittest
{
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("Net"));`)) == [0, 1]);
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("net"));`)) == []);
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("net", {ignoreCase: true}));`)) == [0, 1]);
    assert(recordsOf(run(`return logs(1).records().where(col("payload").contains("id="));`)) == [0, 2]);
    assert(recordsOf(run(`return logs(1).records().where(col("level").range("error", "warn"));`)) == [1, 2]);
    assert(recordsOf(run(`return logs(1).records().where(col("pid").eq(1234)).where(col("tid").eq(1251));`)) == [2, 3]);
}

@("where: regular expressions of a column or of the text of a record")
unittest
{
    assert(recordsOf(run(`return logs(1).records().where(col("tag").matches(re("^d", "i")));`)) == [2, 3]);
    assert(recordsOf(run(`return logs(1).records().where(text(re("id=\\d")));`)) == [0, 2]);
}

@("where: predicates joined by and, or, not")
unittest
{
    assert(recordsOf(run(`const net = col("tag").eq("Net");
        return logs(1).records().where(net.and(text(re("retry"))));`)) == [1]);
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("Net").or(text(re("flushed"))));`)) == [0, 1, 3]);
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("Net").not());`)) == [2, 3]);
}

@("count: a plain number, its caveats kept with the answer")
unittest
{
    assert(numberOf(run(`const n = logs(1).records().where(col("tag").eq("Net")).count(); return n * 10;`)) == 20);
    const trimmed = run(`const n = logs(2).records().count(); return n > 0 ? 1 : 0;`);
    assert(numberOf(trimmed) == 1 && trimmed.value.caveats.trimmed.length == 1, "the head of the stream is gone");
    assert(run(`return logs(1).records().count();`).value.caveats.empty);
}

@("guarded: a wrong argument is an error the program may catch, with the operation and a hint")
unittest
{
    assert(numberOf(run(`try { logs(1).records().where(col("nope").eq("x")); } catch (e) { return 7; } return 0;`)) == 7);
    const column = errorOf(run("const all = logs(1).records();\nreturn all.where(col(\"nope\").eq(\"x\"));"));
    assert(column.kind == ScriptErrorKind.badArgument && column.where == "where" && column.hint.canFind("payload")
        && column.line == 2, column.message ~ " | " ~ column.hint);
    const regex = errorOf(run(`return re("(a)\\1");`));
    assert(regex.kind == ScriptErrorKind.badArgument && regex.where == "re" && regex.message.canFind("character"),
        regex.message);
    foreach (code; [`return logs("1");`, `return logs(0);`, `return logs(1.5);`, `return logs();`,
            `return logs(1).records().where(1);`, `return logs(1).records().where();`, `return col(5);`, `return col("tag").eq({});`,
            `return col("tag").eq("a").and(1);`, `return text("a");`, `return col("tag").matches("a");`,
            `return col("tag").range(1);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument, code ~ ": " ~ error.message);
    }
}

@("install: its values can't be made but by its calls")
unittest
{
    foreach (code; ["const C = logs(1).records().constructor; return new C();", "const C = logs(1).constructor; return new C();",
            `const C = col("a").constructor; C(); return 1;`, "const f = logs(1).records().count; return f.call({});",
            "const f = logs(1).count; return f.call({});"])
        assert(errorOf(run(code)).kind == ScriptErrorKind.script, code);
}

@("guarded: a log closed stops the program, whatever it catches")
unittest
{
    const closed = errorOf(run(`try { logs(7); } catch (e) {} return 1;`));
    assert(closed.kind == ScriptErrorKind.logClosed, closed.message);
    assert(errorOf(run(`try { logs(7); } catch (e) { for (;;); } return 1;`)).kind == ScriptErrorKind.logClosed,
        "and ends at once");
}

@("guarded: the room of a stream and a fault of the engine stop the program too")
unittest
{
    import log_algebra.core_error : internalFault, roomNeeded;

    ScriptError of(Exception fault)
    {
        import log_algebra.core_error : CoreException;

        auto logs = new FailingLogs(cast(CoreException) fault);
        return errorOf(runScript(`try { logs(1).records(); } catch (e) {} return 1;`,
            ScriptHost(logs, new ScriptStop(10.seconds))));
    }

    assert(of(roomNeeded("all")).kind == ScriptErrorKind.roomNeeded);
    const fault = of(internalFault("all", "broken"));
    assert(fault.kind == ScriptErrorKind.internal && fault.message == "broken" && fault.where == "logs",
        "named by the call of the program, not by the engine");
}

@("guarded: a wrong argument the engine finds is named by the call of the program")
unittest
{
    const error = errorOf(run(`return logs(1).records().union(logs(3).records());`)); // the engine's unite refuses
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "union", error.where);
}

@("guarded: a scan the evaluation cancels stops the program")
unittest
{
    import domain.index.match_scan : ScanProgress;
    import log_algebra.evaluation : Evaluation, TestLogs;
    import log_algebra.leased_log : ScanResources;
    import std.parallelism : TaskPool;

    auto logs = new TestLogs(testStores());
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    auto evaluation = new Evaluation(&logs.open, ScanResources(pool, null, () => true));
    scope (exit)
        evaluation.close();
    const error = errorOf(runScript(`try { logs(1).records().where(col("tag").eq("Net")).count(); } catch (e) {} return 1;`,
        ScriptHost(evaluation, new ScriptStop(10.seconds))));
    assert(error.kind == ScriptErrorKind.cancelled && error.where == "count", error.message);
}

@("and, or, not: a predicate past its limits is a wrong argument")
unittest
{
    foreach (code; [`let p = col("tag").eq("a"); for (let i = 0; i < 100; ++i) p = p.not(); return 1;`,
            `let p = col("tag").eq("a"); for (let i = 0; i < 40; ++i) p = p.and(p); return 1;`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("predicate"), error.message);
    }
}

@("logs, where: sets past the memory of values stop the program")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64;
    const error = errorOf(run(`const all = logs(1).records(); for (;;) all.where(col("tag").eq("Net"));`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("guarded: a wrong argument is known by what was thrown, not by its text")
unittest
{
    assert(numberOf(run(`try { col(5); } catch (e) { return e.where === "col" && e.hint ? 1 : 0; } return 2;`)) == 1);
    const again = errorOf(run(`try { col(5); } catch (e) { throw e; }`));
    assert(again.kind == ScriptErrorKind.badArgument && again.where == "col" && again.hint.length
        && again.message == "it takes strings", again.message);
    const copied = errorOf(run(`try { col(5); } catch (e) { throw new Error(e.message); }`));
    assert(copied.kind == ScriptErrorKind.script, copied.message);
}

@("guarded: a promise doesn't hold back the end of the run")
unittest
{
    assert(errorOf(run(`new Promise(() => logs(7)); return 1;`)).kind == ScriptErrorKind.logClosed);
    assert(errorOf(run(`for (;;) new Promise(() => logs(7));`)).kind == ScriptErrorKind.logClosed);
}

@("col, re, eq: a string past its limit is a wrong argument")
unittest
{
    foreach (code; [`return col("a".repeat(5000));`, `return re("a".repeat(5000));`, `return re("a", "i".repeat(5000));`,
            `return col("tag").eq("a".repeat(5000));`, `return col("tag").contains("я".repeat(3000));`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("long"), code ~ ": " ~ error.message);
    }
}

@("col, re, eq: their strings count in the memory of values")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64 << 10;
    foreach (code; [`for (;;) col("a".repeat(1000));`, `for (;;) re("abcdefgh");`,
            `const tag = col("tag"); for (;;) tag.eq("a".repeat(1000));`])
    {
        const error = errorOf(run(code, limits));
        assert(error.kind == ScriptErrorKind.memory, code ~ ": " ~ error.message);
    }
}

@("slice: a window of a set by position, fewer at its end, none past it")
unittest
{
    assert(recordsOf(run(`return logs(1).records().slice(1, 2);`)) == [1, 2]);
    assert(recordsOf(run(`return logs(1).records().slice(3, 10);`)) == [3], "fewer at the end");
    assert(recordsOf(run(`return logs(1).records().slice(4, 1);`)) == [] && recordsOf(run(`return logs(1).records().slice(9, 1);`)) == []);
    assert(recordsOf(run(`return logs(1).records().slice(0, 0);`)) == [], "a limit of none");
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("Disk")).slice(1, 1);`)) == [3], "of a set, by its positions");
    assert(numberOf(run(`return logs(1).records().slice(1, 3).count();`)) == 3);
    assert(recordsOf(run(`return logs(1).records().slice(1, 3).slice(1, 1);`)) == [2]);
}

@("slice: whole non-negative offset and limit only")
unittest
{
    foreach (code; [`return logs(1).records().slice(1);`, `return logs(1).records().slice();`, `return logs(1).records().slice(-1, 2);`,
            `return logs(1).records().slice(1, -2);`, `return logs(1).records().slice("a", 1);`, `return logs(1).records().slice(1.5, 1);`,
            `return logs(1).records().slice(1, 2, 3);`, `return logs(1).records().slice(0, 1e300);`, `return logs(1).records().slice(NaN, 1);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "slice" && error.hint.canFind("slice("),
            code ~ ": " ~ error.message);
    }
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.caveats : Caveats;
    import log_algebra.core_error : internalFault;
    import log_algebra.value : Datum, Number, Scalar;
    import log_script.script_run : ScriptHost;

    // What a program of the test logs found: a set of log 1, the Net records 0 and 1
    private EngineValue keptNet()
    {
        return run(`return logs(1).records().where(col("tag").eq("Net"));`).value;
    }

    // A program run with the values kept given by `kept` (a name that is none is a wrong argument)
    private ScriptOutcome runSaved(string code, EngineValue[string] kept, ScriptLimits limits = ScriptLimits.init)
    {
        import log_algebra.core_error : badArgument;

        return run(code, limits, 10.seconds, null, (string name) {
            if (auto found = name in kept)
                return ScriptResult.of(*found);
            throw badArgument("saved", "nothing is kept as " ~ name, "name it first");
        });
    }
}

@("saved: a value kept, read by a program: a set as the log is now, narrowed, counted, sliced")
unittest
{
    auto kept = ["errors": keptNet()];
    assert(recordsOf(runSaved(`return saved("errors");`, kept)) == [0, 1], "no logs(1).records() in this program");
    assert(numberOf(runSaved(`return saved("errors").count();`, kept)) == 2);
    assert(recordsOf(runSaved(`return saved("errors").where(col("level").eq("warn"));`, kept)) == [1]);
    assert(recordsOf(runSaved(`return saved("errors").slice(1, 5);`, kept)) == [1]);
    assert(recordsOf(runSaved(`return saved("errors").where(text(re("retry")));`, kept)) == [1]);
}

@("saved: a set kept joined with a set of this program")
unittest
{
    auto kept = ["net": keptNet()];
    enum disk = `logs(1).records().where(col("tag").eq("Disk"))`;
    assert(recordsOf(runSaved(`return saved("net").union(` ~ disk ~ `);`, kept)) == [0, 1, 2, 3]);
    assert(recordsOf(runSaved(`return logs(1).records().difference(saved("net"));`, kept)) == [2, 3]);
    assert(recordsOf(runSaved(`return saved("net").intersection(logs(1).records().after(0));`, kept)) == [1]);
}

@("saved: a number, its caveats kept with the answer")
unittest
{
    const trimmed = Caveats(null, false, [DocumentId(2)]);
    auto kept = ["n": EngineValue(Datum(Scalar(Number(42))), trimmed)];
    const answer = runSaved(`return saved("n") + 1;`, kept);
    assert(numberOf(answer) == 43 && answer.value.caveats.trimmed == [DocumentId(2)]);
}

@("saved: an array and an object give their caveats back")
unittest
{
    const trimmed = Caveats(null, false, [DocumentId(2)]);
    ScriptResult object = ScriptResult.objectOf(["any"], [ScriptResult.of(true)]);
    ScriptResult array = ScriptResult.arrayOf([object]);
    object.value.caveats = trimmed;
    array.value.caveats = trimmed;
    foreach (kept; [object, array])
    {
        const outcome = run(`return saved("x");`, ScriptLimits.init, 10.seconds, null, (string) => kept);
        assert(outcome.ok && outcome.result.value.caveats.trimmed == [DocumentId(2)], outcome.error.message);
    }
}

@("saved: the log of a set is asked of the evaluation of the run, once; a program may read two values")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto t = TestEvaluation(testStores());
    auto kept = keptNet();
    const outcome = runScript(`return saved("a").count() + saved("b").count();`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(kept)));
    assert(numberOf(outcome) == 4 && t.logs.opened[DocumentId(1)] == 1);
}

@("saved: a name nothing is kept under, or none given, is a wrong argument the program may catch")
unittest
{
    assert(numberOf(runSaved(`try { saved("nope"); } catch (e) { return e.where === "saved" && e.hint ? 1 : 0; } return 2;`,
        null)) == 1);
    const missing = errorOf(runSaved(`return saved("nope");`, null));
    assert(missing.kind == ScriptErrorKind.badArgument && missing.where == "saved" && missing.hint == "name it first");
    foreach (code; [`return saved();`, `return saved(1);`, `return saved("a", "b");`, `return saved("a".repeat(5000));`])
    {
        const error = errorOf(runSaved(code, ["a": keptNet()]));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "saved", code ~ ": " ~ error.message);
    }
    const none = errorOf(run(`return saved("errors");`));
    assert(none.kind == ScriptErrorKind.badArgument && none.where == "saved", "a run given no values: " ~ none.message);
}

@("saved: a set of a log read anew since it was kept is a log closed, whatever the program catches")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    auto kept = keptNet();
    const stale = errorOf(runScript(`try { saved("errors"); } catch (e) {} return 1;`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(kept))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "saved" && stale.hint.length, stale.message);
}

@("saved: a fault of the lookup ends the program past every catch")
unittest
{
    auto fault = run(`try { saved("a"); } catch (e) {} return 1;`, ScriptLimits.init, 10.seconds, null,
        delegate ScriptResult(string name) { throw internalFault("saved", "broken"); });
    const error = errorOf(fault);
    assert(error.kind == ScriptErrorKind.internal && error.message == "broken", error.message);
}

@("saved: the sets it gives count in the memory of values")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64;
    const error = errorOf(runSaved(`for (;;) saved("errors");`, ["errors": keptNet()], limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

version (unittest)
{
    import log_algebra.value : Moment, RecordRef;

    // The time of logcat `11-03 14:22:01.<ms>` of the test log 1: a time without a year, read in 2000, as UTC
    package long logcatTime(long ms)
    {
        import std.datetime.date : DateTime;
        import std.datetime.systime : SysTime;
        import std.datetime.timezone : UTC;

        return (SysTime(DateTime(2000, 11, 3, 14, 22, 1), UTC()).toUnixTime!long * 1000 + ms) * 1_000_000;
    }
}

@("usedBy: the bytes the cache took and nobody counted yet are used too: the room never wraps")
unittest
{
    assert(usedBy(1000, 0, 400) == 600, "what it may drop is room");
    assert(usedBy(100, 5000, 4000) == 1100, "a question threw: its 5000 bytes not counted, 4000 of them droppable");
}

@("isTimeComparable: of two logs, by number or by a set of each: one log always; two if both are of UTC")
unittest
{
    assert(numberOf(run(`return isTimeComparable(1, 1) ? 1 : 0;`)) == 1, "one log");
    assert(numberOf(run(`return isTimeComparable(logs(1).records(), logs(1).records().slice(1, 1)) ? 1 : 0;`)) == 1, "one log, by sets");
    assert(numberOf(run(`return isTimeComparable(3, logs(3).records()) ? 1 : 0;`)) == 1, "since boot, of one log");
    assert(numberOf(run(`return isTimeComparable(1, 2) ? 1 : 0;`)) == 0, "a local time and UTC");
    assert(numberOf(run(`return isTimeComparable(logs(2).records(), 3) ? 1 : 0;`)) == 0, "UTC and since boot");
    foreach (code; [`return isTimeComparable(1);`, `return isTimeComparable(1, "a");`, `return isTimeComparable(0, 1);`,
            `return isTimeComparable(1, 2, 3);`])
        assert(errorOf(run(code)).where == "isTimeComparable", code);
    assert(errorOf(run(`return isTimeComparable(1, 7);`)).kind == ScriptErrorKind.logClosed, "a log not there");
}

@("answer: a number with a fraction is a number")
unittest
{
    assert(fractionOf(run(`return 2.5;`)) == 2.5);
    assert(numberOf(run(`return 3;`)) == 3, "a whole one as it was");
    assert(errorOf(run(`return NaN;`)).kind == ScriptErrorKind.script);
    assert(errorOf(run(`return Infinity;`)).kind == ScriptErrorKind.script);
}

@("saved: a time, a fraction, a table as they were kept, with their caveats")
unittest
{
    const trimmed = Caveats(null, false, [DocumentId(2)]);
    auto kept = ["t": EngineValue(Datum(Scalar(Moment(logcatTime(120)))), trimmed),
        "f": run(`return 2.5;`).value, "rows": run(`return logs(1).records().materialize(["tag"]);`).value];
    const elapsed = runSaved(`return logs(1).records().lastTimeUtc() - saved("t");`, kept);
    assert(numberOf(elapsed) == 3 && elapsed.value.caveats.trimmed == [DocumentId(2)]);
    assert(scalarOf!Moment(runSaved(`return saved("t");`, kept)).ns == logcatTime(120));
    assert(fractionOf(runSaved(`return saved("f") * 2;`, kept)) == 5);
    assert(tableOf(runSaved(`return saved("rows").slice(1, 1);`, kept)).rowCount == 1);
}

@("saved: a table of sets as the log is now: its groups read; read anew is a log closed")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto kept = ["groups": run(`return logs(1).records().groupBy("tag");`).value];
    assert(recordsOf(runSaved(`return saved("groups").at(1).records;`, kept)) == [2, 3]);
    assert(recordsOf(runSaved(`return saved("groups").at(0).records.where(col("level").eq("warn"));`, kept)) == [1]);
    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    auto groups = kept["groups"];
    const stale = errorOf(runScript(`try { saved("groups"); } catch (e) {} return 1;`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(groups))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "saved", stale.message);
}

@("saved: a record as the log is now: read anew is a log closed; gone from the head of a stream, null and marked")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto kept = ["r": run(`return logs(1).records().at(2);`).value];
    assert(scalarOf!RecordRef(runSaved(`return saved("r");`, kept)).record == 2);
    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    const stale = errorOf(runScript(`try { saved("r"); } catch (e) {} return 1;`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(kept["r"]))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "saved", stale.message);

    const stream = scalarOf!RecordRef(run(`return logs(2).records().at(0);`));
    auto gone = ["g": EngineValue(Datum(Scalar(RecordRef(stream.log, stream.record - 1))))];
    const none = runSaved(`return saved("g");`, gone);
    assert(isNone(none) && none.value.caveats.trimmed == [DocumentId(2)]);
}

@("optionsOf: the options of a call are an object, an array of them a wrong argument with a hint")
unittest
{
    foreach (code; [`logs(1).records().groupBy(re("id=(\\d+)"), 1, [])`, `logs(1).records().extract(re("id=(\\d+)"), 1, [])`,
            `logs(1).records().topMessages(3, [])`, `logs(1).records().histogram(1000, [])`, `logs(1).records().groupBy("tag").sortBy("count", [])`,
            `logs(1).records().precededBy(logs(1).records(), 1000, [])`, `col("tag").eq("Net", [])`])
    {
        const error = errorOf(run(`return ` ~ code ~ `;`));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("options"), code ~ ": "
            ~ error.message);
    }
}
