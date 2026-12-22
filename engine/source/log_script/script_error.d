//! The errors of a run of a script: what went wrong (ScriptError) and what a run keeps of the
//! errors of its calls (ScriptFaults): the one that ended it. Those the program may catch are
//! thrown to it and not kept.
module log_script.script_error;

import log_algebra.core_error : CoreError, CoreErrorKind;
import log_script.script_stop : ScriptStop, StopReason;

//! What went wrong
enum ScriptErrorKind
{
    script, //!< of the program itself: syntax, a throw of JS, a result it may not return
    badArgument, //!< an argument an operation can't take
    memory, //!< a limit of memory
    cancelled,
    timeout,
    roomNeeded, //!< the ring of a stream needed the room of the records
    logClosed,
    internal,
}

//! An error of a run
struct ScriptError
{
    ScriptErrorKind kind;
    string message;
    string where; //!< the operation, if one failed
    string hint;
    int line; //!< in the program, from 1; 0: unknown
    int column; //!< in bytes of UTF-8 of the line, as QuickJS counts, from 1; 0: unknown
}

//! @returns the error of a run stopped by `stop`, in the operation `where`; one stopped for
//!   memory is of the pass that grew past its limits (ScriptStop.overgrowth)
ScriptError stoppedError(const ScriptStop stop, string where = null)
{
    import std.format : format;

    final switch (stop.reason)
    {
    case StopReason.timeout:
        return ScriptError(ScriptErrorKind.timeout, "the program ran out of its time", where,
            "ask less in one program: narrow the sets, stop at a limit");
    case StopReason.memory:
        const growth = stop.overgrowth;
        enum hint = "narrow the set before: where(), slice(), a shorter time";
        if (growth.groups > stop.passGroups)
            return ScriptError(ScriptErrorKind.memory, format!"more than %,d groups in one pass: the engine stopped it"(
                stop.passGroups), growth.where, hint);
        // A pass weighs what it keeps a record of its set before it reads one (groupBy, extract, changes): too
        // many records for it, the groups may still be counted without them; not so when its groups are too many
        enum countHint = hint ~ "; to count the groups, distinct() keeps no records";
        return ScriptError(ScriptErrorKind.memory, format!"one pass would take more than %,d MB: the engine stopped it"(
            stop.passBytes >> 20), growth.where, growth.ofRecords ? countHint : hint);
    case StopReason.roomNeeded:
        return ScriptError(ScriptErrorKind.roomNeeded, "a stream the program read needed the room of its records",
            where, "run the program again: the earlier records of the stream are going");
    case StopReason.cancelled:
    case StopReason.none:
        return ScriptError(ScriptErrorKind.cancelled, "the program was cancelled", where);
    }
}

//! @brief The errors of the calls of one run
struct ScriptFaults
{
    private ScriptError _fault;
    private bool _failed;

    //! @returns true once an error ended the run
    bool failed() const pure nothrow @nogc
    {
        return _failed;
    }

    //! @returns the error that ended the run, the first one
    ScriptError fault() const pure nothrow @nogc
    {
        return _fault;
    }

    //! @brief Ends the run with `error`; the first one stays
    void latch(ScriptError error) pure nothrow @nogc
    {
        if (!_failed)
            _fault = error;
        _failed = true;
    }

    //! @brief ditto, with an error of the engine (scriptErrorOf)
    void latch(in CoreError error, const ScriptStop stop)
    {
        latch(scriptErrorOf(error, stop));
    }
}

//! @returns the error of a run that `error` of the engine ended, the run stopped by `stop` or
//!   not: a cancel of a run out of its time is a timeout, of one stopped for memory or for the
//!   room of its logs that error
ScriptError scriptErrorOf(const CoreError error, const ScriptStop stop)
{
    static ScriptErrorKind kindOf(CoreErrorKind kind) pure nothrow @nogc
    {
        final switch (kind)
        {
        case CoreErrorKind.badArgument:
            return ScriptErrorKind.badArgument;
        case CoreErrorKind.cancelled:
            return ScriptErrorKind.cancelled;
        case CoreErrorKind.roomNeeded:
            return ScriptErrorKind.roomNeeded;
        case CoreErrorKind.logClosed:
            return ScriptErrorKind.logClosed;
        case CoreErrorKind.internal:
            return ScriptErrorKind.internal;
        }
    }

    if (error.kind == CoreErrorKind.cancelled && (stop.reason == StopReason.timeout
            || stop.reason == StopReason.memory || stop.reason == StopReason.roomNeeded))
        return stoppedError(stop, error.where);
    return ScriptError(kindOf(error.kind), error.message, error.where, error.hint);
}

version (unittest)
{
    import std.algorithm.searching : canFind;

    // A stop of a run come for `reason` (none: not stopped)
    private ScriptStop stopFor(StopReason reason)
    {
        import core.time : Duration, hours;

        import log_script.script_limits : ScriptLimits;

        auto stop = reason == StopReason.timeout ? new ScriptStop(Duration.zero)
            : new ScriptStop(1.hours, () => reason == StopReason.cancelled, null, ScriptLimits.init,
                () => reason == StopReason.roomNeeded);
        assert(stop.requested == (reason != StopReason.none) && stop.reason == reason);
        return stop;
    }
}

@("ScriptFaults.latch: the first error ends the run; a cancel of a run out of time is a timeout")
unittest
{
    ScriptFaults faults;
    assert(!faults.failed);
    faults.latch(CoreError(CoreErrorKind.cancelled, "where", "cancelled"), stopFor(StopReason.timeout));
    assert(faults.failed && faults.fault.kind == ScriptErrorKind.timeout && faults.fault.where == "where");
    faults.latch(ScriptError(ScriptErrorKind.internal, "later"));
    assert(faults.fault.kind == ScriptErrorKind.timeout, "the first one stays");
}

@("scriptErrorOf: the kind of the engine's error, its words; a cancel of a run out of time a timeout")
unittest
{
    const room = scriptErrorOf(CoreError(CoreErrorKind.roomNeeded, "count", "room", "again"), stopFor(StopReason.none));
    assert(room == ScriptError(ScriptErrorKind.roomNeeded, "room", "count", "again"));
    assert(scriptErrorOf(CoreError(CoreErrorKind.cancelled, "count", "x"), stopFor(StopReason.cancelled)).kind
        == ScriptErrorKind.cancelled);
    assert(scriptErrorOf(CoreError(CoreErrorKind.cancelled, "count", "x"), stopFor(StopReason.timeout)).kind
        == ScriptErrorKind.timeout);
}

@("scriptErrorOf: a cancel of the engine in a run stopped for the room of its logs is roomNeeded, to run again")
unittest
{
    import std.algorithm.searching : canFind;

    const error = scriptErrorOf(CoreError(CoreErrorKind.cancelled, "count", "cancelled"),
        stopFor(StopReason.roomNeeded));
    assert(error.kind == ScriptErrorKind.roomNeeded && error.where == "count");
    const stopped = stoppedError(stopFor(StopReason.roomNeeded));
    assert(stopped.kind == ScriptErrorKind.roomNeeded && stopped.where is null);
    assert(error.hint.length && error.hint == stopped.hint && error.message == stopped.message,
        "the words of the stop, not those of the engine's cancel: " ~ error.message);
    assert(error.hint.canFind("again"), "to run again: " ~ error.hint);
}

version (unittest)
{
    import log_algebra.leased_log : PassGrowth;

    // A stop of a run of an hour, a pass allowed 10 groups and 2 MiB, the pass `growth` told
    private ScriptStop overgrown(PassGrowth growth)
    {
        import core.time : hours;
        import log_script.script_limits : ScriptLimits;

        ScriptLimits limits;
        limits.passGroups = 10;
        limits.passBytes = 2 << 20;
        auto stop = new ScriptStop(1.hours, null, null, limits);
        stop.grown(growth);
        return stop;
    }
}

@("stoppedError: a run stopped for memory names the pass, the limit it went over and how to ask less")
unittest
{
    const groups = stoppedError(overgrown(PassGrowth("groupBy", 11, 0)), "count");
    assert(groups.kind == ScriptErrorKind.memory && groups.where == "groupBy", "the pass, not the later call");
    assert(groups.message.canFind("10 groups"), "the limit: " ~ groups.message);
    assert(groups.hint.length > 0);
    const bytes = stoppedError(overgrown(PassGrowth("around", 0, 3 << 20)));
    assert(bytes.kind == ScriptErrorKind.memory && bytes.where == "around");
    assert(bytes.message.canFind("2 MB"), "the limit: " ~ bytes.message);
    assert(!bytes.hint.canFind("distinct"), bytes.hint);
    const records = stoppedError(overgrown(PassGrowth("topMessages", 0, 3 << 20, true)));
    assert(records.hint.canFind("distinct()"), "the groups counted without their records: " ~ records.hint);
    const groupsBuilt = stoppedError(overgrown(PassGrowth("groupBy", 3, 3 << 20)));
    assert(!groupsBuilt.hint.canFind("distinct"), "its groups too big: distinct() takes them too: " ~ groupsBuilt.hint);
}

@("scriptErrorOf: a cancel of the engine in a run stopped for memory is the error of memory")
unittest
{
    const error = scriptErrorOf(CoreError(CoreErrorKind.cancelled, "histogram", "cancelled"),
        overgrown(PassGrowth("histogram", 11, 0)));
    assert(error.kind == ScriptErrorKind.memory && error.where == "histogram");
    assert(error.message.canFind("10 groups"), error.message);
}
