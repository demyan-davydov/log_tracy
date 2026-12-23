//! The errors of the record sets: what went wrong (a wrong argument, cancelled, the room of the
//! records needed by the ring of a stream, the log closed or read anew, internal), in which
//! operation of the script (`where`, `first`: a scan deep in an operation names the operation)
//! and what to change. Inside the engine an
//! error is a CoreException; out of it, a CoreError. The errors of the layers below are
//! turned into one here (coreErrorOf).
module log_algebra.core_error;

//! What kind of error
enum CoreErrorKind
{
    badArgument, //!< an argument the operation can't take: change it
    cancelled, //!< the evaluation was stopped from outside
    roomNeeded, //!< the ring of a stream needs the room of the records the evaluation holds: evaluate again
    logClosed, //!< the log is closed, or read anew since the value was made (another generation)
    internal, //!< a fault of the engine
}

//! An error of the record sets
struct CoreError
{
    CoreErrorKind kind;
    string where; //!< the operation of the script, `where`, `blocks`...
    string message; //!< in English
    string hint; //!< what to change; may be empty
}

//! The error of the engine as an exception, carrying its CoreError
class CoreException : Exception
{
    CoreError error;

    this(CoreError error, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(error.message, file, line);
        this.error = error;
    }
}

//! @returns the error of an argument the operation `where` can't take
CoreException badArgument(string where, string message, string hint = null) pure nothrow @safe
{
    return new CoreException(CoreError(CoreErrorKind.badArgument, where, message, hint));
}

//! @returns the error of a fault of the engine in the operation `where`
CoreException internalFault(string where, string message) pure nothrow @safe
{
    return new CoreException(CoreError(CoreErrorKind.internal, where, message));
}

//! @returns the error of a log closed, lost or read anew, met by the operation `where`
CoreException logClosed(string where, string message, string hint = null) pure nothrow @safe
{
    return new CoreException(CoreError(CoreErrorKind.logClosed, where, message, hint));
}

//! @returns the error of an evaluation stopped, in the operation `where`, for the room of the records
//!   of a stream it holds (Records.yields)
CoreException roomNeeded(string where) pure nothrow @safe
{
    return new CoreException(CoreError(CoreErrorKind.roomNeeded, where,
        "the stream needed the room of the records being read", "evaluate again: its earlier records are going"));
}

//! @returns the error of an evaluation cancelled from outside, met by the operation `where`
CoreException cancelled(string where) pure nothrow @safe
{
    return new CoreException(CoreError(CoreErrorKind.cancelled, where, "the evaluation was cancelled"));
}

//! @returns the error `e` as a CoreError of the operation `where` (kept if `e` names one):
//!   a CoreException as it is; a regular expression refused (PortableRegexError, with its position; RegexError, by the
//!   library: too large for it), a value of a
//!   condition that can't be read: badArgument; a text for the window (thrown for wrong
//!   arguments and for logs no longer there alike): `windowText`, which its caller knows; any
//!   other: internal
CoreError coreErrorOf(Exception e, string where, CoreErrorKind windowText = CoreErrorKind.internal)
{
    import log_core.condition_values : ConditionValueError;
    import std.format : format;
    import utils.portable_regex : PortableRegexError, Refusal;
    import utils.text_regex : RegexError;
    import utils.tr_text : english, trTextOf, TrTextException;

    const message = cast(TrTextException) e ? english(trTextOf(e)) : e.msg;

    if (auto core = cast(CoreException) e)
    {
        auto error = core.error;
        if (error.where.length == 0)
            error.where = where;
        return error;
    }
    if (auto regex = cast(PortableRegexError) e)
        return CoreError(CoreErrorKind.badArgument, where, format!"%s, at character %s of the %s"(regex.msg,
            regex.position, regex.refusal == Refusal.badFlag ? "flags" : "expression"),
            regex.refusal == Refusal.unsupported ? "write it in the portable dialect" : null);
    if (cast(RegexError) e)
        return CoreError(CoreErrorKind.badArgument, where, e.msg, "a shorter expression, its repeats {n,m} smaller");
    if (cast(ConditionValueError) e)
        return CoreError(CoreErrorKind.badArgument, where, e.msg);
    return CoreError(cast(TrTextException) e ? windowText : CoreErrorKind.internal, where, message);
}

@("coreErrorOf: an error of the engine as it is, its operation kept or given")
unittest
{
    auto e = new CoreException(CoreError(CoreErrorKind.logClosed, "where", "the log is closed", "open it again"));
    assert(coreErrorOf(e, "first") == CoreError(CoreErrorKind.logClosed, "where", "the log is closed", "open it again"));
    auto bare = new CoreException(CoreError(CoreErrorKind.cancelled, null, "cancelled"));
    assert(coreErrorOf(bare, "count").where == "count");
}

@("coreErrorOf: a refused regular expression is a wrong argument that says where")
unittest
{
    import std.algorithm.searching : canFind;
    import std.exception : collectException;
    import utils.portable_regex : PortableRegex, PortableRegexError;

    auto e = collectException!PortableRegexError(PortableRegex.parse(`(a)\1`));
    const error = coreErrorOf(e, "re");
    assert(error.kind == CoreErrorKind.badArgument && error.where == "re");
    assert(error.message.canFind(e.msg) && error.message.canFind("3"), error.message);
}

@("coreErrorOf: a value of a condition that can't be read is a wrong argument, in English")
unittest
{
    import log_core.condition_values : ConditionValueError;

    const value = coreErrorOf(new ConditionValueError(`"x" is not a number`), "where");
    assert(value.kind == CoreErrorKind.badArgument && value.message == `"x" is not a number`);
}

@("coreErrorOf: a text for the window is no kind of its own: its caller says what it is")
unittest
{
    import utils.tr_text : trText, TrTextException;

    const error = coreErrorOf(new TrTextException(trText("the log is no longer available")), "where");
    assert(error.kind == CoreErrorKind.internal && error.message == "the log is no longer available", error.message);
    const wrong = coreErrorOf(new TrTextException(trText("no column \"{column}\" in this log", "column", "q")), "where",
        CoreErrorKind.badArgument);
    assert(wrong.kind == CoreErrorKind.badArgument && wrong.message == `no column "q" in this log`, wrong.message);
}

@("badArgument, internalFault: the errors of the engine, of an operation")
unittest
{
    auto wrong = badArgument("key", "no group 2", "give a group both have");
    assert(wrong.error == CoreError(CoreErrorKind.badArgument, "key", "no group 2", "give a group both have"));
    assert(wrong.msg == "no group 2");
    assert(internalFault("table", "a row too short").error == CoreError(CoreErrorKind.internal, "table", "a row too short"));
    assert(logClosed("scan", "gone", "open it").error == CoreError(CoreErrorKind.logClosed, "scan", "gone", "open it"));
    assert(cancelled("scan").error.kind == CoreErrorKind.cancelled && cancelled("scan").error.where == "scan");
}

@("coreErrorOf: anything else is a fault of the engine")
unittest
{
    const error = coreErrorOf(new Exception("broken"), "blocks");
    assert(error.kind == CoreErrorKind.internal && error.where == "blocks" && error.message == "broken");
}
