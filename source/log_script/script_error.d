//! The errors of a run of a script: what went wrong (ScriptError) and what a run keeps of the
//! errors of its calls (ScriptFaults): the one that ended it. Those the program may catch are
//! thrown to it and not kept.
module log_script.script_error;

import log_algebra.core_error : CoreError, CoreErrorKind;
import log_script.script_stop : StopReason;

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
    int column;
}

//! @returns the error of a run stopped for `reason`, in the operation `where`
ScriptError stoppedError(StopReason reason, string where = null) pure nothrow @safe
{
    if (reason == StopReason.timeout)
        return ScriptError(ScriptErrorKind.timeout, "the program ran out of its time", where,
            "ask less in one program: narrow the sets, stop at a limit");
    return ScriptError(ScriptErrorKind.cancelled, "the program was cancelled", where);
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
    void latch(in CoreError error, StopReason reason) pure nothrow
    {
        latch(scriptErrorOf(error, reason));
    }
}

//! @returns the error of a run that `error` of the engine ended, the run stopped for `reason`
//!   (none if it wasn't): a cancel of a run out of its time is a timeout
ScriptError scriptErrorOf(const CoreError error, StopReason reason) pure nothrow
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

    if (error.kind == CoreErrorKind.cancelled && reason == StopReason.timeout)
        return stoppedError(reason, error.where);
    return ScriptError(kindOf(error.kind), error.message, error.where, error.hint);
}

@("ScriptFaults.latch: the first error ends the run; a cancel of a run out of time is a timeout")
unittest
{
    ScriptFaults faults;
    assert(!faults.failed);
    faults.latch(CoreError(CoreErrorKind.cancelled, "where", "cancelled"), StopReason.timeout);
    assert(faults.failed && faults.fault.kind == ScriptErrorKind.timeout && faults.fault.where == "where");
    faults.latch(ScriptError(ScriptErrorKind.internal, "later"));
    assert(faults.fault.kind == ScriptErrorKind.timeout, "the first one stays");
}

@("scriptErrorOf: the kind of the engine's error, its words; a cancel of a run out of time a timeout")
unittest
{
    const room = scriptErrorOf(CoreError(CoreErrorKind.roomNeeded, "count", "room", "again"), StopReason.none);
    assert(room == ScriptError(ScriptErrorKind.roomNeeded, "room", "count", "again"));
    assert(scriptErrorOf(CoreError(CoreErrorKind.cancelled, "count", "x"), StopReason.cancelled).kind
        == ScriptErrorKind.cancelled);
    assert(scriptErrorOf(CoreError(CoreErrorKind.cancelled, "count", "x"), StopReason.timeout).kind
        == ScriptErrorKind.timeout);
}
