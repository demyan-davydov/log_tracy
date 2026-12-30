//! What a program of the record sets calls: openLog, openLogById, tab, col, re, text and the methods of their
//! values, each one a call of the engine through one adapter (guarded), and the state of a run
//! they share (ScriptRun), which holds what the run was given (ScriptHost: its logs, stop, investigation and the
//! services of the host, one source for every call). Their values are structs in the memory of QuickJS: a program makes
//! none but by these calls; the properties first and last of a set (its first and last record numbers) are here,
//! its methods firstWhere and lastWhere in script_sets. The times, records and tables and the calls that give them are in
//! script_kinds; a log (openLog, openLogById), its properties and its zone in script_logs; the sets of a set in script_sets; the
//! aggregates in script_tables; the files sent in a log (log.attachments(), log.openAttachment(id)) in
//! script_attachments.
//!
//! The run's state takes two more cares of its own: the memory of what its trees computed (TreeCache: counted
//! as the program's, dropped for what it holds) and the logs let go before a wait (letLogsGo). The investigation of the
//! run, its fields read and written, is script_investigation's; a value kept, read again, script_kept's: the run keeps
//! the queries it read (KeptQueries).
module log_script.script_api;

import core.time : Duration;
import domain.document_id : DocumentId;
import log_algebra.caveats : Caveated, Caveats;
import log_algebra.cells : recordNumberField;
import log_algebra.clock : LogClock;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : badArgument, CoreError;
import log_algebra.log_ref : LogRef;
import log_algebra.log_source : Direction, LogSources, noLimit;
import log_algebra.node_uses : NodeUses;
import log_algebra.message_ranks : MessageRankings;
import log_algebra.tree_cache : TreeCache;
import log_algebra.record_node : RecordNode;
import log_algebra.node_reading : caveatsOf;
import log_algebra.predicate : Predicate;
import log_algebra.table : Table;
import log_algebra.value : RecordRef;
import log_script.script_result : ScriptResult;
import log_script.script_kept : KeptQueries;
import log_script.script_investigation : installInvestigation, InvestigationHost, InvestigationState;
import log_core.condition_values : ModelValue;
import log_core.rule_filter : Check;
import log_script.script_error : ScriptError, ScriptErrorKind, ScriptFaults, stoppedError;
import log_script.script_kinds : atMethod, firstBootMsMethod, firstTimeUtcMethod, timeExtentUtcMethod, JsMoment, JsRecord, JsTable,
    JsSpans, JsWindows, lastBootMsMethod, lastTimeUtcMethod, selectMethod, record, recordNumberProperty,
    recordToJsonMethod, recordValuesProperty, refusedToJsonMethod, table, timeToJsonMethod, toArrayMethod, valueOfMethod;
import log_script.script_limits : ScriptLimits;
import log_script.script_sets : afterMethod, beforeMethod, differenceMethod, firstWhereMethod, intersectionMethod,
    lastWhereMethod, indexOfMethod, recordsMethod, snapshotMethod, timeRangeBootMsMethod, timeRangeMethod, unionMethod;
import log_script.script_spans : atDepthMethod, blocksMethod, containingMethod, duringMethod, durationsMethod,
    endsMethod, gapRunsMethod, orphansMethod, overlappingMethod, overLimitMethod, spansAtMethod, spansCountMethod,
    spansSliceMethod, spanWindowsMethod, startsMethod, unclosedMethod;
import log_script.script_stop : ScriptStop;
import log_script.script_changes : changesMethod, oldChangesFunction;
import log_script.script_tables : distinctMethod, extractMethod, groupByMethod, histogramMethod,
    sortByMethod, tableAtMethod, tableCountMethod, tableSliceMethod, tableTotalProperty, topMessagesMethod;
import log_script.script_times : aroundMethod, clockOffsetsMethod, followedByMethod, notFollowedByMethod,
    notPrecededByMethod, precededByMethod, timeWindowFunction, windowsAtMethod, windowsCountMethod, windowsSliceMethod,
    withinMethod;
import log_script.script_logs : appColumnMethod, columnsMethod, firstRecordNumberMethod, growingMethod, JsLog, logCountMethod, logOf,
    idMethod, loadingMethod, logRecordsMethod, openLogByIdFunction, openLogFunction, waitLoadedMethod, waitRecordsMethod,
    logToJsonMethod, notOfLogMethod, recordsAtMethod, setLogMethod, setOnlyMethods, setTimeZoneMethod, timeKindMethod, timeZoneMethod;
import log_script.script_attachments : AttachmentHost, attachmentsMethod, openAttachmentMethod;
import log_script.script_tabs : JsTab, TabHost, tabActiveMethod, tabAnchoredMethod, tabFilterMethod,
    tabFunction, TabPart, tabSelectedMethod, tabToJsonMethod;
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
    JSClass!JsTab tab;
}

//! What a run is given; the evaluation of `logs` is used by the thread of the script until
//! runScript returns
struct ScriptHost
{
    LogSources logs;
    ScriptStop stop;
    int priority; //!< of the thread of the script (core.thread.Thread); 0: as it is made
    //! The fields of the investigation of the run (`investigation`); none: the run has no investigation, what it writes
    //! goes nowhere
    InvestigationHost investigation;
    //! Notes the zone a program gave a log (log.setTimeZone; null minutes: as the log says) for the
    //! next programs of its investigation, kept with its fields; null: kept by none. It may throw a CoreException (the log gone). It is
    //! called on the thread of the script, before the log reads its times by the zone
    void delegate(DocumentId log, Nullable!int minutes) zoneGiven;
    //! Opens the log at a path a program gave (openLog), its format detected (`format` null) or the format of that
    //! id; null: programs of this host open none. It throws a CoreException: badArgument for a path that can't be
    //! opened. It and those below are called on the thread of the script
    DocumentId delegate(string path, string format) openLog;
    //! Takes the log of an id a program gave (openLogById): a tab of the user, a log of an investigation; null:
    //! programs of this host take none by id. It throws a CoreException: badArgument for an id it may not take,
    //! logClosed for one let go
    DocumentId delegate(DocumentId id) openLogById;
    //! The tabs of the user (tab(id)); null: there are none to read
    TabHost tabs;
    //! The files sent in the logs (log.attachments(), log.openAttachment(id)); null: none are read
    AttachmentHost attachments;
    //! Whether the log is still loading (log.loading()): not once loaded, nor lost or failed while
    //! loading, which loads no further; null: none is loading
    bool delegate(DocumentId log) loading;
    //! Waits, no longer than `timeout`, until the log has `records` records, until it is loaded if
    //! `records` is null (log.waitRecords, log.waitLoaded). True: it did; false: the time ran out, or,
    //! before it did, the log won't grow any more; null: nothing to wait for. It throws a CoreException for a log gone
    bool delegate(DocumentId log, Nullable!size_t records, Duration timeout) waitLog;
    //! The rankings of messages kept for the pages of topMessages, by this run and those before it (an
    //! investigation's); null: none kept, each page counts its set anew
    MessageRankings ranks;
}

//! One run of a program, on the stack of its thread: what its calls share
package struct ScriptRun
{
    ScriptHost host; //!< what the run was given: its logs, its stop, its investigation and the services of the host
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
    InvestigationState investigation; //!< the state of the fields of its investigation in the run (their host: host.investigation)
    //! the records selected and anchored in the tabs, each as first read in the run (script_tabs): a snapshot
    TabPart[DocumentId] tabSelections, tabAnchors;
    KeptQueries queries; //!< the sets kept as queries the run read (the fields of its investigation)
    //! the trees of the first or last time since boot of a set (script_kinds.bootEdge), by the set and the column and
    //! the end: built and counted in `uses` once a set, however often a program asks
    Rebindable!(const RecordNode)[string][const(RecordNode)] bootEdges;
}

//! A record set of a program: described, run when a value of it is asked for (force)
package struct JsRecords
{
    const(RecordNode) node;
    private Rebindable!(const RecordNode) last; // the set of its last record, null until it is asked for (lastOf)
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
        .method!firstBootMsMethod("firstBootMs").method!lastBootMsMethod("lastBootMs")
        .method!atMethod("at").method!selectMethod("select").method!toArrayMethod("toArray")
        .method!setLogMethod("log").method!firstWhereMethod("firstWhere").method!lastWhereMethod("lastWhere")
        .property!setFirstProperty("first").property!setLastProperty("last").method!unionMethod("union")
        .method!intersectionMethod("intersection").method!differenceMethod("difference")
        .method!afterMethod("after").method!beforeMethod("before").method!recordsMethod("records")
        .method!indexOfMethod("indexOf").method!snapshotMethod("snapshot").method!timeRangeMethod("timeRange")
        .method!timeRangeBootMsMethod("timeRangeBootMs").method!timeExtentUtcMethod("timeExtentUtc").method!groupByMethod("groupBy")
        .method!distinctMethod("distinct").method!topMessagesMethod("topMessages")
        .method!changesMethod("changes")
        .method!extractMethod("extract").method!histogramMethod("histogram").method!aroundMethod("around")
        .method!withinMethod("within").method!precededByMethod("precededBy").method!followedByMethod("followedBy")
        .method!notPrecededByMethod("notPrecededBy").method!notFollowedByMethod("notFollowedBy")
        .method!clockOffsetsMethod("clockOffsets").method!blocksMethod("blocks").method!gapRunsMethod("gapRuns")
        .method!waitFirstMethod("waitFirst")
        .method!setToJsonMethod("toJSON").build();
    auto log = context.defineClass!JsLog("Log");
    log.method!logRecordsMethod("records").method!recordsAtMethod("recordsAt").method!idMethod("id")
        .method!logCountMethod("count")
        .method!growingMethod("growing").method!firstRecordNumberMethod("firstRecordNumber")
        .method!columnsMethod("columns").method!appColumnMethod("appColumn")
        .method!timeKindMethod("timeKind").method!setTimeZoneMethod("setTimeZone")
        .method!timeZoneMethod("timeZone").method!logToJsonMethod("toJSON")
        .method!loadingMethod("loading").method!waitLoadedMethod("waitLoaded")
        .method!waitRecordsMethod("waitRecords").method!attachmentsMethod("attachments")
        .method!openAttachmentMethod("openAttachment");
    static foreach (op; setOnlyMethods)
        log.method!(notOfLogMethod!op)(op);
    run.classes.log = log.build();
    run.classes.moment = context.defineClass!JsMoment("Time").method!valueOfMethod("valueOf")
        .method!timeToJsonMethod("toJSON").method!timeToJsonMethod("toString").build();
    run.classes.record = context.defineClass!JsRecord("Record").method!recordToJsonMethod("toJSON")
        .property!recordNumberProperty(recordNumberField).property!recordValuesProperty("values").build();
    run.classes.windows = context.defineClass!JsWindows("TimeWindows").method!windowsCountMethod("count")
        .method!windowsAtMethod("at").method!windowsSliceMethod("slice").method!(refusedToJsonMethod!JsWindows)("toJSON")
        .build();
    run.classes.spans = context.defineClass!JsSpans("SpanSet").method!spansCountMethod("count")
        .method!spansAtMethod("at").method!spansSliceMethod("slice").method!unclosedMethod("unclosed")
        .method!orphansMethod("orphans").method!overLimitMethod("overLimit").method!atDepthMethod("atDepth")
        .method!startsMethod("starts").method!endsMethod("ends").method!durationsMethod("durations")
        .method!overlappingMethod("overlapping").method!containingMethod("containing").method!duringMethod("during")
        .method!spanWindowsMethod("windows").method!(refusedToJsonMethod!JsSpans)("toJSON").build();
    run.classes.table = context.defineClass!JsTable("Table").method!tableSliceMethod("slice")
        .method!tableCountMethod("count").method!tableAtMethod("at").method!sortByMethod("sortBy")
        .method!(refusedToJsonMethod!JsTable)("toJSON").property!tableTotalProperty("total").build();
    {
        import log_script.script_library : familiarForms;

        // a run stopped before it starts stops this too: the library, then the program, say so
        auto install = context.tryEval(familiarForms, "library");
        if (!install.isException) // the prototypes in the order of the parameters of familiarFormsCode
            cast(void) install.tryCall(run.classes.table.prototype, run.classes.records.prototype,
                run.classes.record.prototype, run.classes.moment.prototype, run.classes.log.prototype);
    }
    run.classes.column = context.defineClass!JsColumn("Column")
        // neq and in: models write them (docs/experiments/2026-12-18-mcp-assist.md, runs 6 and 7)
        .method!eqMethod("eq").method!neMethod("ne").method!neMethod("neq").method!inMethod("in")
        .method!containsMethod("contains").method!betweenMethod("between").method!geMethod("ge").method!leMethod("le")
        // gte and lte: models write them (docs/stories/top-messages-pages.md)
        .method!geMethod("gte").method!leMethod("lte").method!matchesMethod("matches").build();
    run.classes.regex = context.defineClass!JsRegex("Regex")
        .method!regexAndMethod("and").method!regexOrMethod("or").method!regexNotMethod("not").build();
    run.classes.predicate = context.defineClass!JsPredicate("Predicate")
        .method!andMethod("and").method!orMethod("or").method!notMethod("not").build();
    run.classes.tab = context.defineClass!JsTab("Tab").method!tabFilterMethod("filter")
        .method!tabSelectedMethod("selected").method!tabAnchoredMethod("anchored")
        .method!tabActiveMethod("active").method!tabToJsonMethod("toJSON").build();
    context.setGlobalFunction!openLogFunction("openLog");
    context.setGlobalFunction!openLogByIdFunction("openLogById");
    context.setGlobalFunction!tabFunction("tab");
    context.setGlobalFunction!colFunction("col");
    context.setGlobalFunction!oldChangesFunction("changes");
    context.setGlobalFunction!reFunction("re");
    context.setGlobalFunction!textFunction("text");
    context.setGlobalFunction!isTimeComparableFunction("isTimeComparable");
    context.setGlobalFunction!timeWindowFunction("timeWindow");
    installInvestigation(context, run);
}

// Every call of a program goes through here, its errors named by it. A wrong argument is an
// error the program may catch. Anything else (the stop of the run, a log closed, a fault) is kept as the end of the
// run, thrown past every catch, and every later call refuses
package Value guarded(ref Context context, string op, scope Value delegate(ref ScriptRun run) call)
{
    import log_algebra.core_error : CoreErrorKind, coreErrorOf;

    auto run = cast(ScriptRun*) JS_GetContextOpaque(context.handle);
    if (!run.faults.failed && run.host.stop.requested)
        run.faults.latch(stoppedError(run.host.stop, op));
    if (run.faults.failed)
        return halted(context, run.faults.fault.message);
    try
    {
        auto result = call(*run);
        if (run.host.stop.requested)
            run.faults.latch(stoppedError(run.host.stop, op));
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
        run.faults.latch(error, run.host.stop);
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
            clocks[i] = run.host.logs.outline(id, op).clock; // the clock now: a set keeps none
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
        return run.classes.regex.wrap(context, JsRegex(parsedRegex(run, pattern, flags)));
    });
}

// The regular expression of `pattern` and `flags` in the portable dialect, counted in the memory of the program
private PortableRegex parsedRegex(ref ScriptRun run, string pattern, string flags)
{
    auto regex = PortableRegex.parse(pattern, flags);
    hold(run, pattern.length * RegexNode.sizeof); // its tree, roughly
    return regex;
}

//! @returns the regular expression `v` is: re(pattern, flags), or a literal of JS /pattern/flags read as
//!   re(source, flags), its text checked by the portable dialect as a string of re is (no translation: the dialect is
//!   the part JS reads alike); null if `v` is neither. Models wrote text(/fatal|crash/i) and were refused (5 of 45
//!   errors of a series, docs/stories/top-messages-pages.md)
//! @throws CoreException (badArgument) for a flag of a literal other than i, s, m and g, y (g and y change no match:
//!   left out), or a pattern the dialect refuses
package Nullable!PortableRegex regexOfValue(ref ScriptRun run, ref Value v, string op)
{
    import quickjs_ng.c_api : JS_IsRegExp;
    import std.typecons : nullable;

    auto found = run.classes.regex.tryUnwrap(v);
    if (!found.isNull)
        return nullable(found.get.regex);
    if (!v.isObject || !JS_IsRegExp(v.raw))
        return Nullable!PortableRegex.init;
    auto source = v["source"], given = v["flags"];
    const pattern = textOf(run, source, op);
    string flags;
    foreach (flag; textOf(run, given, op))
        if (flag == 'i' || flag == 's' || flag == 'm')
            flags ~= flag;
        else if (flag != 'g' && flag != 'y')
            throw badArgument(op, "the flag " ~ flag ~ " of a literal of JS is none of re's: flags i, s, m",
                `/timeout/i, re("timeout", "i")`);
    return nullable(parsedRegex(run, pattern, flags));
}

// text(re(...)) or text("as it is", {ignoreCase}): a string is the text it finds, as col(id).contains finds it, in
// the text of the record. Models wrote text("battery_detached") and were refused (5 of 69 errors of a series,
// docs/stories/top-messages-pages.md)
private Value textFunction(Context context, Value, scope Value[] args)
{
    import std.conv : to;

    return guarded(context, "text", (ref ScriptRun run) {
        if (args.length == 0 || !args[0].isString)
            return predicate(context, run, textPredicate(regexOf(run, args, "text")), "text");
        enum usage = `text("connection lost"), text("lost", {ignoreCase: true}); text(re("lost|dropped", "i"))`;
        if (args.length > 2)
            throw badArgument("text", "it takes the text to find and may take options", usage);
        if (args.length == 2)
            optionsOf(args[1], "{ignoreCase}", "text", usage);
        const ignoreCase = args.length == 2 && args[1]["ignoreCase"].to!bool;
        const found = textOf(run, args[0], "text");
        if (found.length == 0)
            throw badArgument("text", "the text to find is empty", usage);
        const condition = Predicate.condition(null, Check.Contains, ModelValue(found), ignoreCase);
        return predicate(context, run, JsPredicate(condition, 1, 1), "text");
    });
}

// set.slice(from, to): as an array's slice; below 0 from the end, which a set reaches without its count. It was
// slice(offset, limit): models wrote it as JS's (slice(274055, 274066) for 11 records) and were refused or got far
// more than they meant (docs/experiments/2026-12-18-mcp-assist.md, runs 6 and 7); spans and tables slice alike
private Value sliceMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import std.conv : text;

    return guarded(context, "slice", (ref ScriptRun run) {
        enum usage = "set.slice(20, 40): the records from position 20 to 39; set.slice(-10): the last 10";
        const ends = sliceEnds(args, usage);
        if ((ends.from < 0 || ends.to < 0) && run.host.loading !is null && run.host.loading(self.node.log.log))
            throw badArgument("slice", text("a position below 0 counts from the end, and log ", self.node.log.log.toInt,
                " is still loading: a set of it holds only the records loaded so far, maybe none yet"),
                "log.waitLoaded() first, then slice()");
        // from the end: the last records, without the count of the set (an end of 0 is before the first: none)
        if (ends.from < 0 && ends.to < 0) // the end not given (long.min) too
        {
            const skipped = ends.to == long.min ? 0 : cast(size_t) -ends.to;
            const taken = cast(size_t) -ends.from > skipped ? cast(size_t) -ends.from - skipped : 0;
            return records(context, run, RecordNode.sliceByCount(self.node, skipped, taken, true));
        }
        const window = ends.within(ends.from < 0 || ends.to < 0 ? force(run, self.node, "slice").value.numbers.length
            : size_t.max);
        return records(context, run, RecordNode.slice(self.node, window.from, window.to));
    });
}

//! @returns the position of at(k) of a program, as an array's at: a whole number, below 0 from the end. Models
//! wrote at(-1) for the last, as JS's, and were refused (docs/experiments/2026-12-18-mcp-assist.md, run 8)
//! @throws CoreException badArgument for another value
package long atPosition(ref Value v, string usage)
{
    return wholePosition(v, "at", "a position", usage);
}

// The position `v` of `op` as a whole number, as given: below 0 it counts from the end, as an array's, for the
// caller to count. @throws badArgument naming it `what` for anything but a whole number
private long wholePosition(ref Value v, string op, string what, string usage)
{
    import std.math : abs, floor;

    if (v.isNumber)
    {
        const number = v.to!double;
        if (abs(number) <= 2.0 ^^ 53 && number == floor(number))
            return cast(long) number;
    }
    throw badArgument(op, what ~ " is a whole number (below 0: from the end)", usage);
}

//! @returns the index of the position `k` of at(k) in `count` things, none before the first or past the last
package imported!"std.typecons".Nullable!size_t atIndex(long k, size_t count)
{
    import std.typecons : Nullable;

    if (k >= 0)
        return cast(size_t) k < count ? Nullable!size_t(cast(size_t) k) : Nullable!size_t.init;
    return cast(size_t) -k <= count ? Nullable!size_t(count - cast(size_t) -k) : Nullable!size_t.init;
}

//! The ends an array's slice(from, to) is given: whole numbers, below 0 counted from the end; `to` long.min when
//! left out (to the end)
package struct SliceEnds
{
    long from, to;

    //! @returns these ends as positions in `count` things (size_t.max: not known, the ends are 0 or more), from
    //! and to, for the slice of the engine (log_algebra: none when `to` is `from` or before it); `to` size_t.max
    //! when left out
    auto within(size_t count) const
    {
        import std.typecons : tuple;

        static size_t at(long end, size_t count)
        {
            if (end >= 0)
                return count == size_t.max || cast(size_t) end < count ? cast(size_t) end : count;
            return cast(size_t) -end < count ? count - cast(size_t) -end : 0;
        }

        return tuple!("from", "to")(at(from, count), to == long.min ? size_t.max : at(to, count));
    }
}

//! @returns the ends of slice(from[, to]) of a program, as an array's slice
//! @throws CoreException badArgument for no ends, more than two, or one that is not a whole number
package SliceEnds sliceEnds(scope Value[] args, string usage)
{
    if (args.length < 1 || args.length > 2)
        throw badArgument("slice", "it takes the position to start at and may take one to end before, as an "
            ~ "array's slice", usage);
    const from = wholePosition(args[0], "slice", "the start", usage);
    const to = args.length == 2 && !args[1].isUndefined ? wholePosition(args[1], "slice", "the end", usage) : long.min;
    return SliceEnds(from, to);
}

// The options `v` of a call of `op`, a plain object (not an array, not a value of the engine) of the fields `names`
// ("{column}"): a set given for options was read as one and failed on its fields it lacks (set.per)
package ref Value optionsOf(return ref Value v, string names, string op, string usage)
{
    import quickjs_ng.c_api : JS_GetClassID;

    enum plainObject = 1; // JS_CLASS_OBJECT of QuickJS: an object literal, not an array nor a value of a class
    if (!v.isObject || JS_GetClassID(v.raw) != plainObject)
        throw badArgument(op, "the options are an object: " ~ names, usage);
    // A name it does not take is refused, not left unread: an old name ({timeout} until 2026-12-20) or a misspelt one
    // would change nothing and say nothing (waitLoaded waiting a minute)
    import log_script.script_return : ownNames;
    import std.algorithm.iteration : map, splitter;
    import std.algorithm.searching : canFind;
    import std.string : strip;

    auto context = v.context;
    string[] given;
    if (ownNames(context, v, given))
        foreach (name; given)
            if (!names.strip("{}").splitter(",").map!(n => n.strip).canFind(name))
                throw badArgument(op, "it takes no option " ~ name ~ ": its options are " ~ names, usage);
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

// A position of an argument in `set`, as position(); below 0 over a log still loading it says so: count() - 1 of a set
// read before its log loaded is the usual way to it
package size_t positionInSet(ref ScriptRun run, const RecordNode set, ref Value v, string op, string what, string usage)
{
    notBelowZeroWhileLoading(run, set, v, op, what);
    return position(v, op, what, usage);
}

//! @throws CoreException badArgument for a position `v` below 0 (from the end) of a set of a log still loading: the
//! set holds only the records loaded so far
package void notBelowZeroWhileLoading(ref ScriptRun run, const RecordNode set, ref Value v, string op, string what)
{
    import std.conv : text;

    if (v.isNumber && v.to!double < 0 && run.host.loading !is null && run.host.loading(set.log.log))
        throw badArgument(op, text(what, " is below 0, and log ", set.log.log.toInt, " is still loading: a set of it "
            ~ "holds only the records loaded so far, maybe none yet"), "log.waitLoaded() first, then count() and at()");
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

// JSON.stringify of a set: {count, first, last}, the numbers of its first and last records (none of an empty set), as
// a row of a table has them; as count() and at() find them, holding none of its numbers past the memory of values.
// It was refused: models wrote out rows with their sets (4 of 69 errors of a series, docs/stories/top-messages-pages.md)
private Value setToJsonMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "toJSON", (ref ScriptRun run) {
        const count = counted(run, self.node, "toJSON");
        auto written = context.newObject();
        written["count"] = plain(context, run, cast(double) count.value, count.caveats);
        const first = recordAt(run, self.node, 0, "toJSON");
        if (first.value.isNull)
            return written;
        const last = recordAt(run, lastOf(run, self), 0, "toJSON");
        written["first"] = plain(context, run, first.value.get.record, first.caveats);
        written["last"] = plain(context, run, last.value.get.record, last.caveats);
        return written;
    });
}

// set.first and set.last: the numbers of its first and last records, null of an empty set, as its answer, a row of
// a table and JSON.stringify of it have them (the records a predicate matches first: firstWhere)
private Value setFirstProperty(Context context, ref JsRecords self)
{
    return guarded(context, "first", (ref ScriptRun run) => firstNumberOf(context, run, self.node, "first"));
}

private Value setLastProperty(Context context, ref JsRecords self)
{
    return guarded(context, "last", (ref ScriptRun run) => firstNumberOf(context, run, lastOf(run, self), "last"));
}

// The set of the last record of `self`, made once: the run keeps what it knows of each node asked about, and a loop to
// set.last asks at each of its steps
package const(RecordNode) lastOf(ref ScriptRun run, ref JsRecords self)
{
    if (self.last.get is null)
    {
        enum backward = true; // a slice of one from the end
        holdNodes(run, 1);
        self.last = RecordNode.sliceByCount(self.node, 0, 1, backward);
    }
    return self.last;
}

// The number of the first record of `node`, null if it has none
private Value firstNumberOf(ref Context context, ref ScriptRun run, const RecordNode node, string op)
{
    const found = recordAt(run, node, 0, op);
    return found.value.isNull ? plainNull(context, run, found.caveats)
        : plain(context, run, found.value.get.record, found.caveats);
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

// col(x).ne(v): eq(v).not(), as a model writes it
private Value neMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "ne", (ref ScriptRun run) => predicate(context, run,
        JsPredicate(Predicate.not(conditionOf(run, self.id, Check.Equals, args, "ne")), 2, 2), "ne"));
}

// col(x).in(["a", "b"], {ignoreCase}): x one of the values, eq of each joined by or; the values one by one too
// (col(x).in("a", "b")), as a model writes them
private Value inMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "in", (ref ScriptRun run) {
        enum usage = `col("level").in(["error", "fatal"], {ignoreCase: true})`;
        const listed = args.length >= 1 && args[0].isArray;
        if (args.length == 0 || (listed && args.length > 2))
            throw badArgument("in", "it takes an array of values and may take options", usage);
        if (listed && args.length == 2)
            optionsOf(args[1], "{ignoreCase}", "in", usage);
        const ignoreCase = listed && args.length == 2 && args[1]["ignoreCase"].to!bool;
        // each value read where it is, none kept in an array of D: the collector of D would move or free a value of
        // JS behind its runtime's back (a crash of the server, docs/experiments/2026-12-18-mcp-assist.md)
        Predicate[] each;
        const count = listed ? cast(size_t) args[0].length : args.length;
        if (count > run.limits.predicateNodes) // before each is copied
            throw predicateTooLarge("in");
        if (listed)
            foreach (k; 0 .. count)
            {
                auto v = args[0][k];
                each ~= Predicate.condition(self.id, Check.Equals, valueOf(run, v, "in"), ignoreCase);
            }
        else
            foreach (ref v; args)
                each ~= Predicate.condition(self.id, Check.Equals, valueOf(run, v, "in"), ignoreCase);
        if (each.length == 0)
            throw badArgument("in", "it takes some values to be one of", usage);
        return predicate(context, run, JsPredicate(each.length == 1 ? each[0] : Predicate.anyOf(each),
            each.length + (each.length > 1), 1 + (each.length > 1)), "in");
    });
}

private Value containsMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "contains",
        (ref ScriptRun run) => checked(context, run, self.id, Check.Contains, args, "contains"));
}

// col(id).between(min, max), both included. It was range(min, max): a range of the conventions excludes its end
// (2026-12-20, docs/stories/top-messages-pages.md)
private Value betweenMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "between", (ref ScriptRun run) {
        if (args.length != 2)
            throw badArgument("between", "it takes two bounds, both included", `col("level").between("error", "warn")`);
        return bounded(context, run, self.id, valueOf(run, args[0], "between"), valueOf(run, args[1], "between"),
            "between");
    });
}

// col(id).ge(v): v or above (a level: v or less severe, as levels go fatal, error, warn, info, debug, verbose)
private Value geMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "ge", (ref ScriptRun run) {
        if (args.length != 1)
            throw badArgument("ge", "it takes one bound, included", `col("pid").ge(1000)`);
        return bounded(context, run, self.id, valueOf(run, args[0], "ge"), ModelValue(open: true), "ge");
    });
}

// col(id).le(v): v or below (a level: v or more severe)
private Value leMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "le", (ref ScriptRun run) {
        if (args.length != 1)
            throw badArgument("le", "it takes one bound, included", `col("level").le("warn")`);
        return bounded(context, run, self.id, ModelValue(open: true), valueOf(run, args[0], "le"), "le");
    });
}

// The predicate that `column` is from `min` to `max`, both included (an open one: no bound)
private Value bounded(ref Context context, ref ScriptRun run, string column, ModelValue min, ModelValue max, string op)
{
    return predicate(context, run, JsPredicate(Predicate.range(column, min, max), 1, 1), op);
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

// re(...).and, or, not: of the predicate of the text the regular expression is (textPredicate)
private Value regexAndMethod(Context context, ref JsRegex self, scope Value[] args)
{
    return guarded(context, "and", (ref ScriptRun run) {
        auto text = textPredicate(self.regex);
        return joined!(Predicate.allOf)(context, run, text, args, "and");
    });
}

private Value regexOrMethod(Context context, ref JsRegex self, scope Value[] args)
{
    return guarded(context, "or", (ref ScriptRun run) {
        auto text = textPredicate(self.regex);
        return joined!(Predicate.anyOf)(context, run, text, args, "or");
    });
}

private Value regexNotMethod(Context context, ref JsRegex self, scope Value[] args)
{
    return guarded(context, "not", (ref ScriptRun run) {
        const text = textPredicate(self.regex);
        return predicate(context, run, JsPredicate(Predicate.not(text.predicate), text.nodes + 1, text.depth + 1),
            "not");
    });
}

// The predicate of the text of a record (the column null of Predicate.matching) by `regex`: text(re(...)), and a
// regular expression where a predicate is taken (predicateOfValue, re(...).and). Its memory is counted where it
// becomes a value of the program (predicate) or, not one, by predicateOfValue
private JsPredicate textPredicate(PortableRegex regex)
{
    return JsPredicate(Predicate.matching(null, regex), 1, 1);
}

// Counts `bytes` made for the program outside the memory of JS; past the limit the run ends
package void hold(ref ScriptRun run, size_t bytes)
{
    run.tally.bytes += bytes;
    if (run.tally.bytes > run.limits.valueBytes)
        run.faults.latch(ScriptError(ScriptErrorKind.memory, "the values of the program took too much memory", null,
            "narrow the sets: filter before, keep fewer of them"));
}

//! What a node of the tree of a set takes till the run ends: itself, its sources and its entries in the tables of the
//! run (NodeUses, TreeCache). Rough, as measured: docs/experiments/2026-12-23-node-memory.md
package enum size_t nodeBytes = 1024;

// Counts `nodes` new ones the run keeps to its end, as hold does. Of a tree added to run.uses, those NodeUses.addTree
// says are new; of a slice asked of a value but not added (at(-k), last: the value isn't built on twice for it), 1
package void holdNodes(ref ScriptRun run, size_t nodes)
{
    if (nodes)
        hold(run, nodes * nodeBytes);
}

// The clock the log `log` is read by now: a set keeps none
package LogClock clockNow(ref ScriptRun run, const LogRef log)
{
    return run.host.logs.outline(log.log, "clock").clock;
}

// Refuses a predicate the log of `node` can't take, where it is written: the tree is run later
package void checkPredicate(ref ScriptRun run, const RecordNode node, const Predicate p, string op)
{
    import log_algebra.predicate : compile;

    compile(p, run.host.logs.outline(node.log.log, op).columns, op);
}

//! @returns the records of the set `node`, all of them, computed now (kept for the run), with their caveats. `node`
//! is a value of the program (records()), or the caller counts it in run.uses first: force counts nothing
package Caveated!ComputedRecords force(ref ScriptRun run, const RecordNode node, string op)
{
    auto source = run.host.logs.of(node.log.log, op);
    allowCache(run);
    const found = source.scanTree(node, run.cache, noLimit, Direction.forward, op);
    settleCache(run, node);
    return Caveated!ComputedRecords(found, caveatsOf(node, found.reading));
}

//! @returns how many records the set `node` has, with its caveats. Their numbers are kept for what is asked next, as
//!   long as the memory of the program has room for them; past it they are only counted
package Caveated!size_t counted(ref ScriptRun run, const RecordNode node, string op)
{
    auto source = run.host.logs.of(node.log.log, op);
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
    auto source = run.host.logs.of(node.log.log, op);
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

    run.host.logs.release();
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

//! @returns how many bytes are left to the values of the program (ScriptLimits.valueBytes): what a value it is
//!   about to make may take, the sets its cache may drop counted as room
package size_t valueRoom(ref ScriptRun run)
{
    const most = run.limits.valueBytes, used = usedBy(run);
    return used < most ? most - used : 0;
}

//! @brief Makes room for `bytes` the program is about to hold (a value sized by valueRoom): drops the sets its cache
//!   keeps for asking again, but that of `spare`, as far as the memory of the program asks
package void makeRoom(ref ScriptRun run, size_t bytes, const RecordNode spare)
{
    const most = run.limits.valueBytes, used = run.tally.bytes + (run.cache.bytes - run._cacheHeld);
    if (used + bytes <= most)
        return;
    run.cache.shed(used + bytes - most, spare);
    settleCache(run, spare);
}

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
    holdNodes(run, run.uses.addTree(node));
    return run.classes.records.wrap(context, JsRecords(node));
}

// The computed set `set` as a value of the program, its memory counted
package Value records(ref Context context, ref ScriptRun run, Caveated!ComputedRecords set)
{
    hold(run, set.value.numbers.bytes);
    return records(context, run, RecordNode.of(set.value, set.caveats));
}

//! The predicate `p` as a value of the program, if within the limits
package Value predicate(ref Context context, ref ScriptRun run, JsPredicate p, string op)
{
    if (p.nodes > run.limits.predicateNodes || p.depth > run.limits.predicateDepth)
        throw predicateTooLarge(op);
    hold(run, Predicate.sizeof);
    return run.classes.predicate.wrap(context, p);
}

private Exception predicateTooLarge(string op)
{
    return badArgument(op, "the predicate is too large",
        "join fewer conditions: one regular expression can take alternatives");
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
    return predicate(context, run, JsPredicate(conditionOf(run, column, check, args, op), 1, 1), op);
}

// The condition `check` on `column` of the arguments of `op`: a value, maybe options {ignoreCase}
private Predicate conditionOf(ref ScriptRun run, string column, Check check, scope Value[] args, string op)
{
    const usage = `col("tag").` ~ op ~ `("net", {ignoreCase: true})`;
    if (args.length < 1 || args.length > 2)
        throw badArgument(op, "it takes a value and may take options", usage);
    if (args.length == 2)
        optionsOf(args[1], "{ignoreCase}", op, usage);
    const ignoreCase = args.length == 2 && args[1]["ignoreCase"].to!bool;
    return Predicate.condition(column, check, valueOf(run, args[0], op), ignoreCase);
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
        // As JS writes it: the shortest text that reads back as it. to!string of a double keeps 6 digits: 123491.7
        // was 123492, and found other records without an error
        return ModelValue(textOf(run, v, op));
    }
    throw badArgument(op, "a value of a condition is a string or a number");
}

// The string at `at` of a call of `count` arguments, as textOf copies it: not always UTF-8
package string stringOf(ref ScriptRun run, scope Value[] args, size_t at, size_t count, string op, string usage)
{
    if (args.length != count || !args[at].isString)
        throw badArgument(op, "it takes strings", usage);
    return textOf(run, args[at], op);
}

// A copy of the string `v` of an argument, its length checked before it is copied, its memory counted. Not
// always UTF-8: QuickJS keeps a lone half of a surrogate pair, as 3 bytes (`ED A0 80`)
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
        auto found = regexOfValue(run, args[0], op);
        if (!found.isNull)
            return found.get;
    }
    throw badArgument(op, "it takes a regular expression", `re("pattern", "i")`);
}

//! @returns the predicate `v` is: a predicate, or a regular expression (re(...), /.../) as the predicate of the text
//!   of the record, text(re(...)); null if neither. Models wrote where(re(...)) and re(...).or(...) (41 programs of
//!   4652 of the series of Sonnet; 4 of 45 errors of one, docs/stories/top-messages-pages.md)
package Nullable!JsPredicate predicateOfValue(ref ScriptRun run, ref Value v, string op)
{
    import std.typecons : nullable;

    auto found = run.classes.predicate.tryUnwrap(v);
    if (!found.isNull)
        return nullable(found.get);
    auto regex = regexOfValue(run, v, op);
    if (regex.isNull)
        return Nullable!JsPredicate.init;
    hold(run, Predicate.sizeof); // not a value of the program: predicate() doesn't count it
    return nullable(textPredicate(regex.get));
}

private Nullable!JsPredicate predicateOf(ref ScriptRun run, scope Value[] args, string op)
{
    if (args.length == 1)
    {
        auto found = predicateOfValue(run, args[0], op);
        if (!found.isNull)
            return found;
    }
    if (args.length >= 1 && args[0].isFunction)
        throw functionAsPredicate(op);
    throw badArgument(op, "it takes a predicate", `col("tag").eq("net"), text(re("timeout"))`);
}

// The refusal of a function of JS given for a predicate: a model often writes where(r => ...)
package imported!"log_algebra.core_error".CoreException functionAsPredicate(string op)
{
    return badArgument(op, "it takes a predicate of col() and text(), not a function of JavaScript: no record is "
        ~ "read into JavaScript", `where(r => r.level === "fatal") is where(col("level").eq("fatal")); `
        ~ `r.text.includes("x") is text(re("x")); && is .and(), || .or(), ! .not()`);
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
    assert(numberOf(run("return openLogById(1).count();")) == 4);
    assert(recordsOf(run("return openLogById(1).records();")) == [0, 1, 2, 3]);
}

@("where: conditions of a column")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Net"));`)) == [0, 1]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("net"));`)) == []);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("net", {ignoreCase: true}));`)) == [0, 1]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").ne("net", {ignoreCase: true}));`)) == [2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("payload").contains("id="));`)) == [0, 2]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("level").between("error", "warn"));`)) == [1, 2]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("pid").eq(1234)).where(col("tid").eq(1251));`)) == [2, 3]);
}

@("text: a string is the text it finds as it is, its punctuation too; a regular expression as before")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().where(text("id="));`)) == [0, 2]);
    assert(recordsOf(run(`return openLogById(1).records().where(text("retry 3 of"));`)) == [1]);
    assert(recordsOf(run(`return openLogById(1).records().where(text("i.="));`)) == [], "a dot is a dot");
    assert(recordsOf(run(`return openLogById(1).records().where(text(re("i.=")));`)) == [0, 2]);
    assert(recordsOf(run(`return openLogById(1).records().where(text("a\\tb"));`)) == [], "a tab is a character");
    assert(recordsOf(run(`return openLogById(1).records().where(text("RETRY", {ignoreCase: true}));`)) == [1]);
    assert(errorOf(run(`return openLogById(1).records().where(text(""));`)).where == "text", "nothing to find");
}

@("a literal of JS /.../ is a regular expression wherever re() is: its text and flags read as re(source, flags)")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().where(text(/i.=/));`)) == [0, 2]);
    assert(recordsOf(run(`return openLogById(1).records().where(text(/RETRY/i));`)) == [1]);
    assert(recordsOf(run(`return openLogById(1).records().where(text(/retry/gy));`)) == [1], "g and y change no match");
    assert(numberOf(run(`const r = openLogById(1).records();
        return r.groupBy(/id=(\\d+)/, 1).count === r.groupBy(re("id=(\\d+)"), 1).count
            && r.extract(/id=(\\d+)/, 1).count === r.extract(re("id=(\\d+)"), 1).count ? 1 : 0;`)) == 1);
    const dialect = errorOf(run(`return openLogById(1).records().where(text(/(?<=a)b/));`));
    assert(dialect.kind == ScriptErrorKind.badArgument && dialect.message.canFind("lookbehind"), dialect.message);
    const flag = errorOf(run(`return openLogById(1).records().where(text(/a/u));`));
    assert(flag.kind == ScriptErrorKind.badArgument && flag.where == "text" && flag.message.canFind("u"), flag.message);
}

@("a regular expression is a predicate of the text of the record wherever a predicate is: where(re(...)), re().and/or/not()")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().where(re("i.="));`)) == [0, 2]);
    assert(recordsOf(run(`return openLogById(1).records().where(/RETRY/i);`)) == [1], "a literal too");
    assert(recordsOf(run(`return openLogById(1).records().where(re("retry").or(text("id=")));`)) == [0, 1, 2]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Net").and(re("retry")));`))
        == recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Net").and(text(re("retry"))));`)));
    assert(recordsOf(run(`return openLogById(1).records().where(re("retry").not());`)) == [0, 2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().where(re("i.=").and(col("tag").eq("Disk")));`))
        == recordsOf(run(`return openLogById(1).records().where(text(re("i.=")).and(col("tag").eq("Disk")));`)),
        "re().and() as text(re()).and()");
    assert(recordsOf(run(`return openLogById(1).records().where(re("retry").or(/id=/));`))
        == recordsOf(run(`return openLogById(1).records().where(text(re("retry")).or(text(re("id="))));`)),
        "re().or() of a literal");
    assert(recordsOf(run(`return openLogById(1).records().firstWhere(re("id="), 2);`)) == [0, 2]);
}

@("JSON.stringify of a set: its count and the numbers of its first and last records, as a row of a table has them")
unittest
{
    assert(numberOf(run(`const r = openLogById(1).records();
        return JSON.stringify(r.where(col("tag").eq("Net"))) === '{"count":2,"first":0,"last":1}'
            && JSON.stringify(r.where(col("tag").eq("x"))) === '{"count":0}'
            && JSON.stringify(r.groupBy("tag").at(0)).includes('"records":{"count":2,"first":0,"last":1}') ? 1 : 0;`)) == 1);
}

@("JSON.stringify of a set holds none of its numbers: a set past the memory of values is written out as count() is")
unittest
{
    import core.time : seconds;
    import domain.document_id : DocumentId;
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_script.script_limits : ScriptLimits;
    import log_script.script_run : runScript, testHost;
    import log_script.script_stop : ScriptStop;

    auto t = TestEvaluation([DocumentId(1): storeOf(10_000)]);
    ScriptLimits limits;
    limits.valueBytes = 8_000; // far below the numbers of 10,000 records
    const outcome = runScript(`const odd = openLogById(1).records().where(text(re("[13579]$")));
        return JSON.parse(JSON.stringify(odd)).count === odd.count() ? 1 : 0;`,
        testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits)), limits);
    assert(outcome.ok, outcome.error.message);
    assert(numberOf(outcome) == 1);
}

@("return: a number that is not finite (NaN, an infinity) is null, as JSON.stringify writes it")
unittest
{
    assert(isNone(run(`return 0 / 0;`)) && isNone(run(`return 1 / 0;`)));
}

@("a property a set, a record or a table does not have is an error that says what it has, not undefined")
unittest
{
    import std.algorithm.searching : canFind;

    const records = errorOf(run(`return openLogById(1).records().slice(0, 2).rows;`));
    assert(records.message.canFind("array of records"), records.message);
    assert(errorOf(run(`return openLogById(1).records().at(0).payload;`)).message.canFind("values.payload"));
    assert(errorOf(run(`return openLogById(1).records().groupBy("tag").first;`)).message.canFind("array of rows"));
    assert(numberOf(run(`const s = openLogById(1).records(), r = s.at(0), t = s.groupBy("tag");
        const fine = s.then === undefined && r.then === undefined && t.then === undefined && s.length === 4
            && typeof s.hasOwnProperty === "function" && String(r).length > 0 && r.number === 0 && t.at(0).count === 2;
        return fine ? 1 : 0;`)) == 1, "what they have, what any object has, and then of an awaited value");
}

@("a property a value lacks: the error names the nearest names it has, the value that has it, the column of a record")
unittest
{
    import std.algorithm.searching : canFind;

    const near = errorOf(run(`return openLogById(1).records().intersect(openLogById(1).records());`)).message;
    assert(near.canFind("intersection"), near);
    const ofLog = errorOf(run(`return openLogById(1).records().recordsAt([[0, 2]]);`)).message;
    assert(ofLog.canFind("log.recordsAt"), ofLog);
    const column = errorOf(run(`return openLogById(1).records().at(0).tag;`)).message;
    assert(column.canFind("record.values.tag"), column);
    const table = errorOf(run(`return openLogById(1).records().groupBy("tag").sortby("count");`)).message;
    assert(table.canFind("sortBy"), table);
}

@("options: a name a call does not take is a wrong argument naming those it takes (an old name too: timeout)")
unittest
{
    static struct Call { string code, where, takes; }
    foreach (call; [Call(`openLogById(1).waitLoaded({timeout: 100})`, "waitLoaded", "timeoutMs"),
            Call(`openLogById(1).records().topMessages(5, {lest: true})`, "topMessages", "least"),
            Call(`text("a", {ignorecase: true})`, "text", "ignoreCase"),
            Call(`openLogById(1).records().groupBy("tag").sortBy("count", {desc: true})`, "sortBy", "descending")])
    {
        const error = errorOf(run(call.code ~ "; return 1;"));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == call.where
            && error.message.canFind(call.takes), call.code ~ ": " ~ error.message);
    }
    assert(numberOf(run(`return openLogById(1).records().topMessages(5, {least: true, from: 0}).count();`)) > 0,
        "those it takes");
}

@("between, ge, le: bounds included, ge and le of one (gte, lte as models write them); a duration in milliseconds")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().where(col("pid").ge(1234));`)) == [0, 1, 2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("level").le("warn"));`)) == [1, 2], "fatal to warn");
    assert(recordsOf(run(`return openLogById(1).records().where(col("level").gte("info"));`)) == [0, 3]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("level").lte("error"));`)) == [2]);
    // DLT: the timestamp of records 1 and 2 at 1.5 s and 2.25 s since the start of the ECU, as a program reads it: ms
    assert(recordsOf(runOnDlt(`return openLogById(1).records().where(col("timestamp").between(1000, 2000));`)) == [1]);
    assert(recordsOf(runOnDlt(`return openLogById(1).records().where(col("timestamp").ge(2250));`)) == [2]);
    assert(numberOf(runOnDlt(`const r = openLogById(1).records();
        return r.where(col("timestamp").le(r.at(1).values.timestamp)).count();`)) == 1);
}

@("eq, between: a number with a fraction in a condition is taken as it is, not cut to 6 digits: the time of a record finds it")
unittest
{
    // 123.4567 s since the start of the ECU and on, a record each 0.7 ms
    uint[] ticks;
    foreach (i; 0 .. 100)
        ticks ~= 1_234_567 + i * 7;
    enum of = "const c = col('timestamp'), s = openLogById(1).records(), v = s.at(50).values.timestamp; return s.where(";
    foreach (asked; [`c.eq(v)`, `c.in([v])`])
        assert(recordsOf(runOnDlt(of ~ asked ~ ");", ticks)) == [50], asked);
    assert(numberOf(runOnDlt(of ~ "c.ge(v)).count();", ticks)) == 50);
    assert(numberOf(runOnDlt(of ~ "c.between(s.firstBootMs(), s.lastBootMs())).count();", ticks)) == 100);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq(0.1));`)) == [], "a text, as JS writes it");
    assert(errorOf(run(`return openLogById(1).records().where(col("pid").ge(NaN));`)).kind == ScriptErrorKind.badArgument);
}

@("in: more values than a predicate may have are refused before they are read")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 1 << 20; // the values read would be 40 MB
    const error = errorOf(run(`return col("tag").in(new Array(10000).fill("x".repeat(4096)));`, limits));
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "in" && error.message.canFind("too large"),
        error.message);
}

@("holdNodes: a set of many intervals weighs its nodes; set.last asked over and over weighs nothing more, at(-k) does")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 4 << 20;
    enum pairs = `const l = openLogById(1), p = []; for (let i = 0; i < 1000; ++i) p.push([2 * i, 2 * i + 1]); `;
    assert(numberOf(run(pairs ~ `return l.recordsAt(p).count();`, limits)) > 0);
    assert(errorOf(run(pairs ~ `for (let k = 0; k < 100; ++k) l.recordsAt(p); return 1;`, limits)).kind
        == ScriptErrorKind.memory);
    enum set = `const s = openLogById(1).records(); let n = 0; for (let i = 0; i < 20000; ++i) n += `;
    assert(numberOf(run(set ~ `s.last; return n;`, limits)) == 60_000);
    assert(numberOf(run(set ~ `s.at(-1).number; return n;`, limits)) == 60_000);
    assert(errorOf(run(set ~ `s.at(-2).number; return n;`, limits)).kind == ScriptErrorKind.memory);
}

@("re: a regular expression too large for the engine is a wrong argument, which a program may catch")
unittest
{
    enum large = `openLogById(1).records().where(text(re("(\\w+\\s){1,5000}"))).count()`;
    const error = errorOf(run(`return ` ~ large ~ `;`));
    assert(error.kind == ScriptErrorKind.badArgument && error.hint.canFind("repeat"), error.message ~ "; " ~ error.hint);
    assert(numberOf(run(`try { ` ~ large ~ `; } catch (e) { return 7; } return 1;`)) == 7);
}

@("in, toArray: no value of a program is left in the memory of D, whose collector would free it after its runtime")
unittest
{
    import core.memory : GC;

    enum code = `let n = 0; for (let i = 0; i < 200; ++i) n += openLogById(1).records()`
        ~ `.where(col("tag").in(["Net", "Disk", "a", "b", "c"])).where(col("tag").in("Net", "Disk")).toArray().length;`
        ~ ` return n;`;
    foreach (k; 0 .. 20)
    {
        assert(numberOf(run(code)) == 800);
        GC.collect();
    }
}

@("where: a column one of some values (in), as an array or one by one, and neq for ne, as a model writes them")
unittest
{
    import log_script.script_error : ScriptErrorKind;

    enum all = `return openLogById(1).records()`;
    assert(recordsOf(run(all ~ `.where(col("tag").in(["Net", "Nope"]));`)) == [0, 1]);
    assert(recordsOf(run(all ~ `.where(col("tag").in(["net", "disk"], {ignoreCase: true}));`)) == [0, 1, 2, 3]);
    assert(recordsOf(run(all ~ `.where(col("tag").in("Disk", "Net"));`)) == [0, 1, 2, 3], "one by one");
    assert(recordsOf(run(all ~ `.where(col("tag").neq("Net"));`)) == [2, 3]);
    foreach (code; [all ~ `.where(col("tag").in([]));`, all ~ `.where(col("tag").in());`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "in" && error.hint.canFind("in(["), code);
    }
}

@("where: regular expressions of a column or of the text of a record")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").matches(re("^d", "i")));`)) == [2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().where(text(re("id=\\d")));`)) == [0, 2]);
}

@("where: predicates joined by and, or, not")
unittest
{
    assert(recordsOf(run(`const net = col("tag").eq("Net");
        return openLogById(1).records().where(net.and(text(re("retry"))));`)) == [1]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Net").or(text(re("flushed"))));`)) == [0, 1, 3]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Net").not());`)) == [2, 3]);
}

@("count: a plain number, its caveats kept with the answer")
unittest
{
    assert(numberOf(run(`const n = openLogById(1).records().where(col("tag").eq("Net")).count(); return n * 10;`)) == 20);
    const trimmed = run(`const n = openLogById(2).records().count(); return n > 0 ? 1 : 0;`);
    assert(numberOf(trimmed) == 1 && trimmed.value.caveats.trimmed.length == 1, "the head of the stream is gone");
    assert(run(`return openLogById(1).records().count();`).value.caveats.empty);
}

@("re: a lone half of a surrogate pair in the pattern or the flags is a wrong argument, not the end of the run")
unittest
{
    assert(numberOf(run(`try { re("a\uD83D"); } catch (e) { return 7; } return 0;`)) == 7);
    const pattern = errorOf(run(`return re("a\uD83D");`));
    assert(pattern.kind == ScriptErrorKind.badArgument && pattern.where == "re"
        && pattern.message.canFind("surrogate"), pattern.message);
    assert(errorOf(run(`return re("a", "\uDC00");`)).kind == ScriptErrorKind.badArgument);
}

@("changes: a method of a set and of its parts")
unittest
{
    assert(numberOf(run(`return openLogById(1).records().changes({per: "tag"}).count;`)) == 4);
    assert(numberOf(run(`return openLogById(1).records().where(col("tag").eq("none")).changes().count;`)) == 0);
}

@("where: a function of JS is refused as such, the hint showing the predicate that takes its place")
unittest
{
    foreach (code; [`return openLogById(1).records().where(r => r.level === "fatal");`,
            `return openLogById(1).records().firstWhere(function (r) { return true; });`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("function")
            && error.hint.canFind(`col("level").eq("fatal")`),
            code ~ ": " ~ error.message ~ " | " ~ error.hint);
    }
}

@("guarded: a wrong argument is an error the program may catch, with the operation and a hint")
unittest
{
    assert(numberOf(run(`try { openLogById(1).records().where(col("nope").eq("x")); } catch (e) { return 7; } return 0;`)) == 7);
    const column = errorOf(run("const all = openLogById(1).records();\nreturn all.where(col(\"nope\").eq(\"x\"));"));
    assert(column.kind == ScriptErrorKind.badArgument && column.where == "where" && column.hint.canFind("payload")
        && column.line == 2, column.message ~ " | " ~ column.hint);
    const regex = errorOf(run(`return re("(a)\\1");`));
    assert(regex.kind == ScriptErrorKind.badArgument && regex.where == "re" && regex.message.canFind("character"),
        regex.message);
    foreach (code; [`return openLogById("1");`, `return openLogById(0);`, `return openLogById(1.5);`, `return openLogById();`,
            `return openLogById(1).records().where(1);`, `return openLogById(1).records().where();`, `return col(5);`, `return col("tag").eq({});`,
            `return col("tag").eq("a").and(1);`, `return text(1);`, `return col("tag").matches("a");`,
            `return col("tag").between(1);`, `return col("tag").ge();`, `return col("tag").le(1, 2, 3);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument, code ~ ": " ~ error.message);
    }
}

@("install: its values can't be made but by its calls")
unittest
{
    foreach (code; ["const C = openLogById(1).records().constructor; return new C();", "const C = openLogById(1).constructor; return new C();",
            `const C = col("a").constructor; C(); return 1;`, "const f = openLogById(1).records().count; return f.call({});",
            "const f = openLogById(1).count; return f.call({});"])
        assert(errorOf(run(code)).kind == ScriptErrorKind.script, code);
}

@("guarded: a log closed stops the program, whatever it catches")
unittest
{
    const closed = errorOf(run(`try { openLogById(7); } catch (e) {} return 1;`));
    assert(closed.kind == ScriptErrorKind.logClosed, closed.message);
    assert(errorOf(run(`try { openLogById(7); } catch (e) { for (;;); } return 1;`)).kind == ScriptErrorKind.logClosed,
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
        return errorOf(runScript(`try { openLogById(1).records(); } catch (e) {} return 1;`,
            testHost(logs, new ScriptStop(10.seconds))));
    }

    assert(of(roomNeeded("all")).kind == ScriptErrorKind.roomNeeded);
    const fault = of(internalFault("all", "broken"));
    assert(fault.kind == ScriptErrorKind.internal && fault.message == "broken" && fault.where == "openLogById",
        "named by the call of the program, not by the engine");
}

@("guarded: a wrong argument the engine finds is named by the call of the program")
unittest
{
    const error = errorOf(run(`return openLogById(1).records().union(openLogById(3).records());`)); // the engine's unite refuses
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
    const error = errorOf(runScript(`try { openLogById(1).records().where(col("tag").eq("Net")).count(); } catch (e) {} return 1;`,
        testHost(evaluation, new ScriptStop(10.seconds))));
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
    const error = errorOf(run(`const all = openLogById(1).records(); for (;;) all.where(col("tag").eq("Net"));`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("guarded: a wrong argument is known by what was thrown, not by its text")
unittest
{
    assert(numberOf(run(`try { col(5); } catch (e) { return e.where === "col" && e.hint ? 1 : 0; } return 2;`)) == 1);
    const uncaught = errorOf(run(`return col(5);`));
    const again = errorOf(run(`try { col(5); } catch (e) { throw e; }`));
    assert(again.kind == ScriptErrorKind.badArgument && again.where == "col" && again.hint.length
        && again.message == uncaught.message && again.hint == uncaught.hint, again.message);
    const copied = errorOf(run(`try { col(5); } catch (e) { throw new Error(e.message); }`));
    assert(copied.kind == ScriptErrorKind.script, copied.message);
}

@("guarded: a promise doesn't hold back the end of the run")
unittest
{
    assert(errorOf(run(`new Promise(() => openLogById(7)); return 1;`)).kind == ScriptErrorKind.logClosed);
    assert(errorOf(run(`for (;;) new Promise(() => openLogById(7));`)).kind == ScriptErrorKind.logClosed);
}

@("col, re, eq: a string past its limit is a wrong argument")
unittest
{
    import std.conv : to;
    import std.format : format;

    enum limit = ScriptLimits.init.stringBytes, past = limit + 1;
    foreach (code; [format!`return col("a".repeat(%s));`(past), format!`return re("a".repeat(%s));`(past),
            format!`return re("a", "i".repeat(%s));`(past), format!`return col("tag").eq("a".repeat(%s));`(past),
            // past the limit in bytes, not in characters: 2 bytes each
            format!`return col("tag").contains("я".repeat(%s));`(limit / 2 + 1)])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind(limit.to!string),
            code ~ ": " ~ error.message);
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

@("slice: the records of a set from a position to one before another, as an array's slice; fewer at its end")
unittest
{
    enum all = `return openLogById(1).records()`;
    assert(recordsOf(run(all ~ `.slice(1, 3);`)) == [1, 2]);
    assert(recordsOf(run(all ~ `.slice(3, 10);`)) == [3], "fewer at the end");
    assert(recordsOf(run(all ~ `.slice(4, 5);`)) == [] && recordsOf(run(all ~ `.slice(9, 10);`)) == []);
    assert(recordsOf(run(all ~ `.slice(1, 1);`)) == [] && recordsOf(run(all ~ `.slice(3, 1);`)) == [], "none");
    assert(recordsOf(run(all ~ `.where(col("tag").eq("Disk")).slice(1, 2);`)) == [3], "of a set, by its positions");
    assert(numberOf(run(all ~ `.slice(1, 4).count();`)) == 3);
    assert(recordsOf(run(all ~ `.slice(1, 4).slice(1, 2);`)) == [2]);
}

@("slice: to the end without an end; below 0 counted from the end, as an array's slice")
unittest
{
    enum all = `return openLogById(1).records()`;
    assert(recordsOf(run(all ~ `.slice(2);`)) == [2, 3]);
    assert(recordsOf(run(all ~ `.slice(-1);`)) == [3] && recordsOf(run(all ~ `.slice(-9);`)) == [0, 1, 2, 3]);
    assert(recordsOf(run(all ~ `.slice(-3, -1);`)) == [1, 2]);
    assert(recordsOf(run(all ~ `.slice(-3, 0);`)) == [], "an end of 0 is before the first, as an array's");
    assert(recordsOf(run(all ~ `.slice(1, -1);`)) == [1, 2] && recordsOf(run(all ~ `.slice(-2, 4);`)) == [2, 3]);
    assert(recordsOf(run(all ~ `.where(col("tag").eq("Net")).slice(-1);`)) == [1]);
}

@("slice: whole positions only, one or two")
unittest
{
    foreach (code; [`return openLogById(1).records().slice();`, `return openLogById(1).records().slice("a", 1);`,
            `return openLogById(1).records().slice(1.5, 1);`, `return openLogById(1).records().slice(1, 2, 3);`,
            `return openLogById(1).records().slice(0, 1e300);`, `return openLogById(1).records().slice(NaN, 1);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "slice" && error.hint.canFind("slice("),
            code ~ ": " ~ error.message);
    }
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
    assert(numberOf(run(`return isTimeComparable(openLogById(1).records(), openLogById(1).records().slice(1, 2)) ? 1 : 0;`)) == 1, "one log, by sets");
    assert(numberOf(run(`return isTimeComparable(3, openLogById(3).records()) ? 1 : 0;`)) == 1, "since boot, of one log");
    assert(numberOf(run(`return isTimeComparable(1, 2) ? 1 : 0;`)) == 0, "a local time and UTC");
    assert(numberOf(run(`return isTimeComparable(openLogById(2).records(), 3) ? 1 : 0;`)) == 0, "UTC and since boot");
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
    assert(isNone(run(`return NaN;`)) && isNone(run(`return Infinity;`)), "one not finite null");
}

@("optionsOf: the options of a call are an object, an array of them a wrong argument with a hint")
unittest
{
    foreach (code; [`openLogById(1).records().groupBy(re("id=(\\d+)"), 1, [])`, `openLogById(1).records().extract(re("id=(\\d+)"), 1, [])`,
            `openLogById(1).records().topMessages(3, [])`, `openLogById(1).records().histogram(1000, [])`, `openLogById(1).records().groupBy("tag").sortBy("count", [])`,
            `openLogById(1).records().precededBy(openLogById(1).records(), 1000, [])`, `col("tag").eq("Net", [])`,
            `openLogById(1).records().topMessages(3, openLogById(1).records())`, `col("tag").eq("Net", col("tag"))`,
            `openLogById(1).records().changes(openLogById(1).records().at(0))`])
    {
        const error = errorOf(run(`return ` ~ code ~ `;`));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("options"), code ~ ": "
            ~ error.message);
    }
}
