//! A log of domain as the record sets see it (LogSource): the records of a lease taken for one
//! evaluation, scanned in parallel blocks (domain/index/match_scan) on the pool the evaluation
//! is given. The lease and the generation of its log are taken together by the caller, on the
//! thread of the store (as mcp/logs.SessionLogs.lease does): the lease can't tell its
//! generation. Its length is the snapshot of the evaluation.
module log_algebra.leased_log;

import domain.index.match_scan : ScanProgress;
import domain.index.record_store : RecordsLease;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading, LogRef;
import log_algebra.log_source : Direction, LogSource;
import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo;
import std.parallelism : TaskPool;

//! What an evaluation scans with: given by its caller, the same for all its logs
struct ScanResources
{
    TaskPool pool; //!< the threads of the scans: required, no shared pool by default
    ScanProgress progress; //!< counts the records scanned; may be null
    bool delegate() cancelled; //!< called from many threads; once true, it stays true; null: never
}

//! @brief The records of a lease of a log, for one evaluation
final class LeasedLog : LogSource
{
    private LogRef _log;
    private RecordsLease _lease;
    private ScanResources _resources;
    private bool _closed;

    //! @throws CoreException (internal) for a log of more records than a record number holds
    this(LogRef log, RecordsLease lease, ScanResources resources)
    in (resources.pool !is null, "a pool of its own: no shared one by default")
    {
        import log_algebra.core_error : internalFault;

        if (lease.records.length > uint.max)
            throw internalFault("log", "the log has more records than the record sets can number");
        _log = log;
        _lease = lease;
        _resources = resources;
    }

    //! @brief Lets the lease go: the log is closed from then on (logClosed). By the owner of the
    //! evaluation, not while a scan of it runs
    void close() nothrow
    {
        _lease = RecordsLease.init;
        _closed = true;
    }

    override LogReading reading() const
    {
        checkOpen("log");
        return LogReading(_log, _lease.records.length);
    }

    override const(ColumnInfo)[] columns() const
    {
        checkOpen("log");
        return _lease.records.columns;
    }

    //! @throws CoreException (logClosed) once closed
    private void checkOpen(string where) const
    {
        import log_algebra.core_error : logClosed;

        if (_closed)
            throw logClosed(where, "the log was let go by its evaluation", "evaluate again");
    }

    override ComputedRecords scan(const ComputedRecords base, const(LogFilter!wchar) filter, size_t limit,
        Direction direction, string where)
    {
        import domain.anchors : Anchors;
        import domain.index.match_scan : scanMatches;
        import log_algebra.core_error : cancelled, logClosed;
        import log_algebra.log_ref : sharedReading;
        import log_algebra.numbers : RecordNumbers;
        import std.algorithm.mutation : reverse;
        import std.exception : assumeUnique;

        checkOpen(where);
        auto lease = _lease; // its own count of the store, while the blocks read
        const records = lease.records;
        const reading = sharedReading(base.reading, LogReading(_log, records.length), where);
        const numbers = base.numbers.cut(0, reading.snapshot);
        const n = numbers.length;
        const backward = direction == Direction.backward;
        uint[] found;
        bool full = limit == 0;
        Anchors anchors;
        bool delegate() stop = _resources.cancelled;
        if (stop is null)
            stop = () => false;
        const ended = full || scanMatches!uint(records, 0, n, (size_t p) => numbers.at(backward ? n - 1 - p : p),
            filter, anchors, stop,
            (size_t done, const(uint)[] block) {
                const room = limit - found.length;
                found ~= block.length > room ? block[0 .. room] : block;
                full = found.length == limit;
                return !full;
            }, _resources.pool, _resources.progress);
        if (!ended && !full) // at the limit it is no error
        {
            if (records.lost || records.closing)
                throw logClosed(where, "the log was closed or can't be read any more", "open it again");
            throw cancelled(where);
        }
        if (backward)
            found.reverse();
        return ComputedRecords(reading, RecordNumbers.ofSorted(assumeUnique(found)));
    }
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import domain.index.match_scan : scanBlockLength;
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : storeOf, TestSource, numberedLines;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_source : noLimit;
    import log_algebra.numbers : RecordNumbers;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.interval_set : Interval;

    private immutable LogRef testLog = LogRef(DocumentId(1), 3);

    private SearchFilter sevens()
    {
        return SearchFilter.fromChips([SearchChip("seven")]);
    }

    // Whether a test cancels: an object, so that a delegate may hold it (a struct may move)
    private final class Cancel
    {
        shared bool on;
    }

    // A log over `store`, scanned on a pool of its own; the pool is finished when the test ends
    private struct TestLog
    {
        TaskPool pool;
        ScanProgress progress;
        LeasedLog log;
        Cancel cancel;

        this(RecordStore store, LogRef log = testLog)
        {
            import core.atomic : atomicLoad;

            pool = new TaskPool(2);
            progress = new ScanProgress;
            auto flag = cancel = new Cancel;
            this.log = new LeasedLog(log, store.lease, ScanResources(pool, progress, () => atomicLoad(flag.on)));
        }

        ~this()
        {
            if (pool !is null)
                pool.finish(true);
        }
    }

    // Every record of `log`, one run
    private ComputedRecords allOf(LeasedLog log)
    {
        const reading = log.reading;
        return reading.snapshot == 0 ? ComputedRecords(reading) : runsOf(reading, 0, cast(uint)(reading.snapshot - 1));
    }

    private ComputedRecords runsOf(LogReading reading, immutable(uint)[] bounds...)
    {
        import log_algebra.numbers : Run;

        Run[] runs;
        for (size_t i = 0; i + 1 < bounds.length; i += 2)
            runs ~= Run(bounds[i], bounds[i + 1]);
        return ComputedRecords(reading, RecordNumbers.ofRuns(runs));
    }

    private CoreErrorKind errorOf(lazy ComputedRecords action)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        return e.error.kind;
    }

    private uint[] multiplesOf7(uint from, uint to)
    {
        uint[] all;
        foreach (n; from .. to)
            if (n % 7 == 0)
                all ~= n;
        return all;
    }
}

@("LeasedLog: its reading and columns: the lease's length, the format of its records")
unittest
{
    auto store = storeOf(10);
    auto t = TestLog(store);
    assert(t.log.reading == LogReading(testLog, 10));
    assert(t.log.columns == store.format.columns && t.log.columns.length > 0);
}

@("LeasedLog.scan: the records of a base a filter matches, forward and backward, with or without a limit")
unittest
{
    auto t = TestLog(storeOf(100));
    const all = allOf(t.log);
    const found = t.log.scan(all, sevens, noLimit, Direction.forward, "scan");
    assert(found.numbers.array == multiplesOf7(0, 100));
    assert(found.reading == LogReading(testLog, 100));
    assert(t.log.scan(all, sevens, 3, Direction.forward, "scan").numbers.array == [0, 7, 14]);
    assert(t.log.scan(all, sevens, 2, Direction.backward, "scan").numbers.array == [91, 98], "the last ones, in order");
    assert(t.log.scan(all, sevens, noLimit, Direction.backward, "scan").numbers.array == multiplesOf7(0, 100));
    assert(t.log.scan(all, sevens, 0, Direction.forward, "scan").numbers.empty);
}

@("LeasedLog.scan: a base of runs or of a set scans only its records")
unittest
{
    auto t = TestLog(storeOf(100));
    const reading = t.log.reading;
    const runs = runsOf(reading, 10, 30, 50, 56);
    assert(t.log.scan(runs, sevens, noLimit, Direction.forward, "scan").numbers.array == [14, 21, 28, 56]);
    const set = ComputedRecords(reading, RecordNumbers.of([1, 7, 8, 14, 15]));
    assert(t.log.scan(set, sevens, noLimit, Direction.forward, "scan").numbers.array == [7, 14]);
    import log_algebra.operations : after, before;

    assert(t.log.scan(before(after(allOf(t.log), 20), 50), sevens, noLimit, Direction.forward, "scan").numbers.array
        == [21, 28, 35, 42, 49]);
}

@("LeasedLog.scan: a base found when the log was shorter: the result of that length, every number below it")
unittest
{
    import domain.index.test_store : scanRest;

    auto source = new TestSource(numberedLines(0, 20));
    auto store = storeOf(source);
    auto early = TestLog(store);
    const base = allOf(early.log); // every record of the log when it had 20
    source.write(numberedLines(20, 50)); // the log grows
    scanRest(store);
    auto later = TestLog(store);
    assert(later.log.reading.snapshot == 50);
    const found = later.log.scan(base, sevens, noLimit, Direction.forward, "scan");
    assert(found.numbers.array == [0, 7, 14] && found.reading.snapshot == 20);
    assert(later.log.scan(allOf(later.log), sevens, noLimit, Direction.forward, "scan").numbers.array == multiplesOf7(0, 50));
}

@("LeasedLog.scan: a limit stops the scan early, and is no cancel")
unittest
{
    auto t = TestLog(storeOf(8 * scanBlockLength));
    const found = t.log.scan(allOf(t.log), sevens, 3, Direction.forward, "scan");
    assert(found.numbers.array == [0, 7, 14]);
    assert(t.progress.positions < 8 * scanBlockLength, "not every record scanned");
}

@("LeasedLog.scan: a base of another log is a wrong argument, of another generation a log closed")
unittest
{
    auto t = TestLog(storeOf(20));
    const other = runsOf(LogReading(LogRef(DocumentId(2), 3), 20), 0, 19);
    assert(errorOf(t.log.scan(other, sevens, noLimit, Direction.forward, "scan")) == CoreErrorKind.badArgument);
    const older = runsOf(LogReading(LogRef(DocumentId(1), 2), 20), 0, 19);
    assert(errorOf(t.log.scan(older, sevens, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);
}

@("LeasedLog.scan: a log closing or lost is closed; a cancel is a cancel")
unittest
{
    auto closing = storeOf(20);
    auto t = TestLog(closing);
    closing.markClosing();
    assert(errorOf(t.log.scan(allOf(t.log), sevens, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);

    auto source = new TestSource(numberedLines(0, 20));
    auto lost = TestLog(storeOf(source));
    source.lose();
    assert(errorOf(lost.log.scan(allOf(lost.log), sevens, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);

    auto cancelled = TestLog(storeOf(20));
    cancelled.cancel.on = true;
    assert(errorOf(cancelled.log.scan(allOf(cancelled.log), sevens, noLimit, Direction.forward, "scan"))
        == CoreErrorKind.cancelled);
}

@("LeasedLog.scan: its errors name the operation of the script that scans")
unittest
{
    import std.exception : collectException;

    auto source = new TestSource(numberedLines(0, 20));
    auto t = TestLog(storeOf(source));
    const base = allOf(t.log);
    source.lose();
    auto e = collectException!CoreException(t.log.scan(base, sevens, noLimit, Direction.forward, "first"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "first", e.error.where);
    const older = runsOf(LogReading(LogRef(DocumentId(1), 2), 20), 0, 19);
    e = collectException!CoreException(t.log.scan(older, sevens, noLimit, Direction.forward, "last"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "last", e.error.where);
    auto cancelled = TestLog(storeOf(20));
    cancelled.cancel.on = true;
    e = collectException!CoreException(cancelled.log.scan(allOf(cancelled.log), sevens, noLimit, Direction.forward,
        "where"));
    assert(e !is null && e.error.kind == CoreErrorKind.cancelled && e.error.where == "where", e.error.where);
}

@("LeasedLog.close: the log let go is closed, not empty")
unittest
{
    import std.exception : collectException;

    auto t = TestLog(storeOf(20));
    const base = allOf(t.log);
    t.log.close();
    assert(errorOf(t.log.scan(base, sevens, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);
    auto e = collectException!CoreException(t.log.columns);
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
    e = collectException!CoreException(t.log.reading);
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
}

@("LeasedLog.scan: an empty base finds nothing")
unittest
{
    auto t = TestLog(storeOf(20));
    assert(t.log.scan(ComputedRecords(t.log.reading, RecordNumbers.init), sevens, noLimit, Direction.forward, "scan")
        .numbers.empty);
    auto empty = TestLog(storeOf(0));
    assert(empty.log.scan(allOf(empty.log), sevens, noLimit, Direction.backward, "scan").numbers.empty);
}
