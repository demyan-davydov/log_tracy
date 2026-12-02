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

//! A reading of a log a value was computed of: the log, and which records it had then: from `first`
//! to `snapshot`, none if that is not above (of two readings shared: none was in both)
struct LogReading
{
    import log_algebra.clock : LogClock;

    LogRef log;
    size_t snapshot; //!< how many records the log had when the value was computed
    LogClock clock; //!< the clock of the log the value was computed by (given by the evaluation)
    bool growing; //!< more records could come after the snapshot (domain Records.growing)
    size_t first; //!< the first record read then (domain Records.first): those before it are gone, or going
}

//! @returns the reading of what an operation over values of the readings `x` and `y` gives:
//!   from the later first record (those before it are gone) to the shorter snapshot (a record
//!   past it was not judged by both), growing as the shorter one is
//! @throws CoreException: badArgument for different logs, logClosed for different generations
//!   of one (numbers of a log read anew no longer hold) or different clocks (times on the
//!   common axis no longer hold)
LogReading sharedReading(in LogReading x, in LogReading y, string where) pure
{
    import log_algebra.core_error : badArgument, logClosed;

    if (!x.log.sameLog(y.log))
        throw badArgument(where, "values of different logs: an operation of sets takes one log",
            "relate logs by time, not as sets");
    if (x.log.generation != y.log.generation)
        throw logClosed(where, "the log was read anew since one of the values was found: their numbers no longer hold",
            "find them again");
    if (x.clock != y.clock)
        throw logClosed(where, "the clock of the log was set anew since one of the values was found: their times no longer hold",
            "find them again");
    LogReading shared_ = x.snapshot <= y.snapshot ? x : y;
    shared_.first = x.first > y.first ? x.first : y.first;
    return shared_;
}

//! @returns true if a value of the reading `value` may change when the log grows: the log
//!   (read as `log` by the evaluation) grows, or has records past the snapshot of the value
//!   (not judged by it). What marks a result undecided judges by it
bool mayGrow(in LogReading value, in LogReading log) pure nothrow @nogc
{
    return log.growing || value.snapshot < log.snapshot;
}

@("mayGrow: a growing log, or one with records past the value")
unittest
{
    const log = LogReading(LogRef(DocumentId(1), 1), 10);
    assert(!mayGrow(log, log));
    assert(mayGrow(LogReading(LogRef(DocumentId(1), 1), 5), log), "records past the value not judged");
    LogReading growing = log;
    growing.growing = true;
    assert(mayGrow(log, growing));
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

@("sharedReading: the later first record and the shorter snapshot, whichever of the two has them")
unittest
{
    const log = LogRef(DocumentId(1), 2);
    LogReading early = LogReading(log, 40), late = LogReading(log, 100);
    late.first = 30;
    const shared_ = sharedReading(early, late, "x");
    assert(shared_.first == 30 && shared_.snapshot == 40);
    assert(sharedReading(late, early, "x") == shared_);
    early.snapshot = 20;
    assert(sharedReading(early, late, "x").first == 30, "no record of both: an empty reading, no error");
}

@("sharedReading: values of one log by different clocks are of a log closed; the shorter one is growing or not")
unittest
{
    import log_algebra.clock : LogClock;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_core.log_message : TimeKind;
    import std.exception : collectException;

    const log = LogRef(DocumentId(1), 2);
    const utc = LogClock(TimeKind.Absolute), shifted = LogClock(TimeKind.Absolute, 5, true);
    auto e = collectException!CoreException(sharedReading(LogReading(log, 10, utc), LogReading(log, 10, shifted), "unite"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "unite");
    const growing = LogReading(log, 10, utc, true), loaded = LogReading(log, 20, utc, false);
    assert(sharedReading(growing, loaded, "x").growing, "the shorter reading as it was");
}

@("LogRef.sameLog: the same document, whatever its generation")
unittest
{
    assert(LogRef(DocumentId(1), 1).sameLog(LogRef(DocumentId(1), 2)));
    assert(!LogRef(DocumentId(1), 1).sameLog(LogRef(DocumentId(2), 1)));
}
