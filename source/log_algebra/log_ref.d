//! Which log a value of the record sets is of: the document and its generation (one more each
//! time it is read anew, when its records are numbered anew). It holds no lease: the log is
//! taken for an evaluation only (docs/stories/record-sets.md).
module log_algebra.log_ref;

import domain.document_id : DocumentId;

//! A log and the reading of it a value was made of
struct LogRef
{
    DocumentId log;
    uint generation;

    //! @returns true if `other` is of the same log, whatever its generation
    bool sameLog(in LogRef other) const pure nothrow @nogc
    {
        return log == other.log;
    }
}

//! A reading of a log a value was computed of: the log, and how many records it had then
struct LogReading
{
    LogRef log;
    size_t snapshot; //!< how many records the log had when the value was computed
}

//! @returns the reading of what an operation over values of the readings `x` and `y` gives:
//!   the shorter one (a record past it was not judged by both)
//! @throws CoreException: badArgument for different logs, logClosed for different generations
//!   of one (numbers of a log read anew no longer hold)
LogReading sharedReading(in LogReading x, in LogReading y, string where) pure
{
    import log_algebra.core_error : badArgument, logClosed;

    if (!x.log.sameLog(y.log))
        throw badArgument(where, "values of different logs: an operation of sets takes one log",
            "relate logs by time, not as sets");
    if (x.log.generation != y.log.generation)
        throw logClosed(where, "the log was read anew since one of the values was found: their numbers no longer hold",
            "find them again");
    return x.snapshot <= y.snapshot ? x : y;
}

@("sharedReading: the shorter of two readings of one log; another log or generation is an error")
unittest
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import std.exception : collectException;

    const long_ = LogReading(LogRef(DocumentId(1), 2), 100), short_ = LogReading(LogRef(DocumentId(1), 2), 40);
    assert(sharedReading(long_, short_, "x") == short_ && sharedReading(short_, long_, "x") == short_);
    auto e = collectException!CoreException(sharedReading(long_, LogReading(LogRef(DocumentId(2), 2), 10), "unite"));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "unite");
    e = collectException!CoreException(sharedReading(long_, LogReading(LogRef(DocumentId(1), 3), 10), "unite"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
}

@("LogRef.sameLog: the same document, whatever its generation")
unittest
{
    assert(LogRef(DocumentId(1), 1).sameLog(LogRef(DocumentId(1), 2)));
    assert(!LogRef(DocumentId(1), 1).sameLog(LogRef(DocumentId(2), 1)));
}
