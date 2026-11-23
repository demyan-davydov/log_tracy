//! A log as the record sets see it (LogSource): its reading, its columns, and a scan of some
//! of its records for those a filter matches, with a limit and a direction. What is scanned
//! is a base: a computed set, its numbers written out or as runs (every record of the log is
//! one run, log_algebra/operations.all). One implementation reads a log of domain
//! (log_algebra/leased_log); the engine knows no type of domain. The operations ask an
//! evaluation for the log of their values (LogSources, log_algebra/evaluation).
module log_algebra.log_source;

import domain.document_id : DocumentId;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading;
import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo;

//! Which way a scan goes
enum Direction
{
    forward, //!< from the first record of the base: a limit takes the first ones
    backward, //!< from the last: a limit takes the last ones
}

//! No limit to a scan
enum size_t noLimit = size_t.max;

//! @brief A log as the record sets see it. A scan reads the records of one reading of the log,
//! held for an evaluation
interface LogSource
{
    //! @returns the log, its generation and how many records it has for this evaluation
    LogReading reading() const;

    //! @returns the columns its records are decoded with
    const(ColumnInfo)[] columns() const;

    //! @returns the records of `base` that `filter` matches, up to `limit` of them from the start
    //!   of the base (`forward`) or from its end (`backward`); their reading the shorter of the
    //!   base's and the log's, every number below it
    //! @param where - the operation of the script that scans, named by its errors
    //! @throws CoreException: badArgument for a base of another log; logClosed for one of
    //!   another generation, or the log closed or lost while scanning; cancelled
    ComputedRecords scan(const ComputedRecords base, const(LogFilter!wchar) filter, size_t limit, Direction direction,
        string where);
}

//! @brief The logs of an evaluation, by their documents: an operation asks for the log of its
//! values here (several logs for an operation across logs)
interface LogSources
{
    //! @returns the log `log` as this evaluation reads it: the same reading for every operation
    //! @param where - the operation that asks, named by its errors
    //! @throws CoreException: logClosed for a log no longer there or the evaluation over;
    //!   cancelled
    LogSource of(DocumentId log, string where);
}
