//! A log as the record sets see it (LogSource): its reading, its columns, and a scan of some
//! of its records for those a filter matches, with a limit and a direction. What is scanned
//! is a base: a computed set, its numbers written out or as runs (every record of the log is
//! one run, log_algebra/operations.all). And its records by time: those in windows of time,
//! the time of each record of a set, the first and the last time. One implementation reads a log of domain
//! (log_algebra/leased_log); the engine knows no type of domain. The operations ask an
//! evaluation for the log of their values (LogSources, log_algebra/evaluation).
module log_algebra.log_source;

import domain.document_id : DocumentId;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading;
import domain.time_search : TimeInterval;
import log_algebra.key : CompiledKey;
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

//! A record of a base marked (LogSource.mark): which filters matched it, its keys as an
//! opening and as a closing record, its time in the log's own time (its clock not applied)
struct MarkedRecord
{
    uint record;
    uint matched; //!< bit i: the filter i matched it
    bool openKeyed; //!< it has a key as an opening record: openKey
    bool closeKeyed; //!< as a closing record: closeKey
    bool timed; //!< it has a time: ns
    ulong openKey;
    ulong closeKey;
    long ns;
}

//! The records of a base marked, of the shorter reading of the base's and the log's
struct MarkedRecords
{
    LogReading reading;
    MarkedRecord[] rows; //!< in the order of their numbers
}

//! A record, its time in the log's own time and its key as an opening record
struct KeyedTime
{
    uint record;
    long ns;
    ulong key;
}

//! A record and its time, in the log's own time (its clock not applied)
struct TimedRecord
{
    uint record;
    long ns;
}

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

    //! @returns the records of `base` with a time in one of `intervals`, in the log's own time
    //!   (in order, apart), its caveats kept; a record without a time is never one. Time is of
    //!   the first Time column of the log, the axis
    //! @throws CoreException: badArgument for a log without a time column or a base of another
    //!   log; logClosed, cancelled as for scan
    ComputedRecords inTimes(const ComputedRecords base, const(TimeInterval)[] intervals, string where);

    //! @returns each record of `set` that has a time, with it, in the order of their numbers; ditto
    TimedRecord[] timesOf(const ComputedRecords set, string where);

    //! @returns the records of `base` some of `filters` (32 at most) matches, marked: the mask of
    //!   the filters, the keys by `key`, the time on the axis; each record decoded once
    //! @throws CoreException: internal for more than 32 filters; badArgument, logClosed,
    //!   cancelled as for scan
    MarkedRecords mark(const ComputedRecords base, const(LogFilter!wchar)[] filters, const CompiledKey key,
        string where);

    //! @returns each record of `set` with a time and a key as an opening record by `key`, with
    //!   them, in the order of their numbers; each record decoded once
    //! @throws CoreException: badArgument for a log without a time column; logClosed, cancelled
    //!   as for scan
    KeyedTime[] keyedTimesOf(const ComputedRecords set, const CompiledKey key, string where);

    //! @returns true if the times of the records of the log never decrease, as known by its
    //!   time summary; false if they do, or without the summary (no sample is trusted); ditto
    bool inOrder(string where);

    //! @returns true and the time of the first record of the log with one in `ns`; ditto
    bool firstTime(out long ns, string where);

    //! @returns true and the time of the last record with one (not the most) among the records
    //!   below `below` in `ns`; ditto
    bool lastTime(out long ns, size_t below, string where);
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
