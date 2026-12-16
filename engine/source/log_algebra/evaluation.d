//! An evaluation of a program of the record sets: the logs it reads, each leased once, when it
//! is first asked for, and held until the owner of the evaluation lets them go or a wait of the
//! program does (release). One lease per log gives every operation between two waits the same
//! snapshot of it. The leases are taken
//! by the caller's opener (with their generation, on the thread of the store); the scans run
//! on the resources the evaluation is given.
module log_algebra.evaluation;

import domain.document_id : DocumentId;
import domain.index.record_store : RecordsLease;
import log_algebra.leased_log : LeasedLog, ScanResources;
import log_algebra.log_ref : LogRef;
import log_algebra.clock : axisClock, LogClock;
import log_algebra.log_source : LogOutline, LogSource, LogSources;
import log_core.log_format : ColumnInfo;

//! A log as its caller opened it for an evaluation: the lease of its records and the
//! generation of the log they were leased of, taken together
struct OpenedLog
{
    import log_algebra.clock : LogClock;

    LogRef log;
    RecordsLease lease;
    LogClock clock; //!< of the log, as the caller keeps it: LogClock.init reads as its time column
}

//! @brief Opens the log `log` for an evaluation. Called on the thread of the evaluation (from
//! Evaluation.of, inside an operation): it takes the lease and the generation on the thread
//! of the store itself (as mcp/logs.InvestigationLogs.lease), with what of the time summary of the
//! log is built (the passes of a file build it as they load it; without it a read by time reads every
//! record), and waits for them. It judges no generation (the evaluation does) and
//! throws only a CoreException: logClosed for a log no longer there, cancelled for a caller
//! stopping or a store that didn't answer in time
alias LogOpener = OpenedLog delegate(DocumentId log);

//! A log as its caller describes it, none of its records leased
struct DescribedLog
{
    import log_algebra.clock : LogClock;

    const(ColumnInfo)[] columns;
    LogClock clock; //!< as the caller keeps it, as of OpenedLog
}

//! @brief Describes the log `log` for an evaluation, as LogOpener opens it, and throws as it does
alias LogDescriber = DescribedLog delegate(DocumentId log);

//! @brief The logs of one evaluation, each leased once between releases. Used by one thread; its scans run in
//! parallel on its resources. Its owner closes it on every path (`scope (exit) close()`):
//! a lease left to the GC is never let go (its finalizer can't), and the store of the log,
//! its mapped file and its offsets stay open until the process ends
final class Evaluation : LogSources
{
    private LogOpener _open;
    private ScanResources _resources;
    private LeasedLog[DocumentId] _logs;
    private LogDescriber _describe;
    private DescribedLog[DocumentId] _described; // asked once between releases: after a wait the log may be another
    private LogClock[DocumentId] _clocks; // given by reclock: kept for the lease to come
    private uint[DocumentId] _generations; // of the logs let go (release): what was found of them is of these
    private bool _closed;

    //! @param describe - null: a log is described by its lease, taken then
    this(LogOpener open, ScanResources resources, LogDescriber describe = null)
    in (open !is null)
    in (resources.pool !is null || resources.turns !is null, "a pool of its own: no shared one by default")
    {
        _open = open;
        _resources = resources;
        _describe = describe;
    }

    override LogOutline outline(DocumentId log, string where)
    {
        import log_algebra.core_error : CoreException, logClosed;

        if (_closed)
            throw logClosed(where, "the evaluation is over: its logs were let go", "evaluate again");
        if (log !in _logs && _describe is null)
            of(log, where);
        if (auto leased = log in _logs)
            return LogOutline(leased.columns, leased.reading.clock);
        try
        {
            if (log !in _described)
                _described[log] = _describe(log);
            auto described = _described[log];
            const clock = log in _clocks ? _clocks[log] : described.clock;
            return LogOutline(described.columns, axisClock(clock, described.columns));
        }
        catch (CoreException e)
        {
            e.error.where = where;
            throw e;
        }
    }

    override void release()
    {
        foreach (id, leased; _logs)
        {
            _generations[id] = leased.reading.log.generation;
            leased.close();
        }
        _logs = null;
        _described = null; // a log only described may be read anew in another format meanwhile: its new columns
    }

    override void reclock(DocumentId log, LogClock clock, string where)
    {
        _clocks[log] = clock;
        if (auto leased = log in _logs)
            leased.reclock(clock);
    }

    override LogSource of(DocumentId log, string where)
    {
        import log_algebra.core_error : CoreException, internalFault, logClosed;

        if (_closed)
            throw logClosed(where, "the evaluation is over: its logs were let go", "evaluate again");
        if (auto leased = log in _logs)
            return *leased;
        LeasedLog leased;
        try
        {
            auto opened = _open(log);
            if (opened.log.log != log)
                throw internalFault(where, "log " ~ log.toString ~ " was opened as log " ~ opened.log.log.toString);
            if (auto generation = log in _generations)
                if (*generation != opened.log.generation)
                    throw logClosed(where, "the log was read anew while the program waited: what it found of it no "
                        ~ "longer holds", "run the program again");
            // A log too long for record numbers throws here: `opened` lets the lease go
            leased = new LeasedLog(opened.log, opened.lease, _resources, opened.clock);
        }
        catch (CoreException e)
        {
            e.error.where = where; // of the opener or of the log: what failed is the operation that asked
            throw e;
        }
        if (auto clock = log in _clocks)
            leased.reclock(*clock);
        _logs[log] = leased;
        return leased;
    }

    //! @brief Lets every log of the evaluation go: they are closed from then on (logClosed).
    //! By the owner of the evaluation, on every path, not while a scan runs; again: nothing
    void close() nothrow
    {
        foreach (leased; _logs.byValue)
            leased.close();
        _logs = null;
        _described = null;
        _closed = true;
    }
}

version (unittest)
{
    import domain.index.match_scan : ScanProgress;
    import domain.index.record_store : RecordStore;
    import std.parallelism : TaskPool;

    //! The logs of a test by their documents, each of its generation (1 at first); an object,
    //! so that the opener's delegate may hold it (a struct may move)
    final class TestLogs
    {
        size_t[DocumentId] opened; // how many times each log was opened
        import log_algebra.clock : LogClock;

        LogClock[DocumentId] clocks; // of the logs given one; the others: LogClock.init
        private RecordStore[DocumentId] _stores;
        private uint[DocumentId] _generations;

        this(RecordStore[DocumentId] stores)
        {
            _stores = stores;
            foreach (id, _; stores)
                _generations[id] = 1;
        }

        //! @brief The log `id` is read anew from now on: its generation is one more
        void readAnew(DocumentId id)
        {
            ++_generations[id];
        }

        size_t described; // how many times a log was described

        DescribedLog describe(DocumentId id)
        {
            import log_algebra.core_error : logClosed;

            auto store = id in _stores;
            if (store is null)
                throw logClosed("open", "no log " ~ id.toString ~ " in this test", "open it");
            ++described;
            auto lease = store.lease;
            return DescribedLog(lease.records.columns, clocks.get(id, LogClock.init));
        }

        OpenedLog open(DocumentId id)
        {
            import log_algebra.core_error : logClosed;

            auto store = id in _stores;
            if (store is null)
                throw logClosed("open", "no log " ~ id.toString ~ " in this test", "open it");
            ++opened.require(id, 0);
            return OpenedLog(LogRef(id, _generations[id]), store.lease, clocks.get(id, LogClock.init));
        }
    }

    //! An evaluation of the logs of a test, scanned on a pool of its own; closed and the pool
    //! finished when the test ends
    struct TestEvaluation
    {
        TaskPool pool;
        ScanProgress progress;
        shared(size_t)* decodes; // the records its trees decoded
        TestLogs logs;
        Evaluation evaluation;

        @disable this(this);

        //! @param cancelled, grown - those of its scans (ScanResources); null: none
        this(RecordStore[DocumentId] stores, bool delegate() cancelled = null,
            bool delegate(in imported!"log_algebra.leased_log".PassGrowth) grown = null)
        {
            pool = new TaskPool(2);
            progress = new ScanProgress;
            decodes = new shared size_t;
            logs = new TestLogs(stores);
            auto resources = ScanResources(pool, progress, cancelled, grown);
            resources.decodes = decodes;
            evaluation = new Evaluation(&logs.open, resources, &logs.describe);
        }

        ~this()
        {
            if (evaluation !is null)
                evaluation.close();
            if (pool !is null)
                pool.finish(true);
        }
    }
}

@("Evaluation.of: one lease per log, however many times an evaluation asks for it")
unittest
{
    import domain.index.test_store : storeOf;

    auto t = TestEvaluation([DocumentId(1): storeOf(10), DocumentId(2): storeOf(20)]);
    auto first = t.evaluation.of(DocumentId(1), "where");
    assert(t.evaluation.of(DocumentId(1), "first") is first);
    assert(t.evaluation.of(DocumentId(2), "where").reading.snapshot == 20);
    assert(t.logs.opened == [DocumentId(1): size_t(1), DocumentId(2): 1]);
}

@("Evaluation.outline: columns and clock with no lease; of a leased log, as the lease has them")
unittest
{
    import domain.index.test_store : storeOf;

    auto t = TestEvaluation([DocumentId(1): storeOf(10)]);
    const before = t.evaluation.outline(DocumentId(1), "where");
    assert(before.columns.length && t.logs.opened.length == 0);
    t.evaluation.of(DocumentId(1), "count");
    assert(t.evaluation.outline(DocumentId(1), "where") == before);
}

@("Evaluation.outline: a log is described once, whatever is asked of it before its lease")
unittest
{
    import domain.index.test_store : storeOf;

    auto t = TestEvaluation([DocumentId(1): storeOf(10)]);
    foreach (i; 0 .. 3)
        t.evaluation.outline(DocumentId(1), "where");
    t.evaluation.reclock(DocumentId(1), LogClock.zoned(120), "setTimeZone");
    assert(t.evaluation.outline(DocumentId(1), "timeZone").clock.zoneMinutes == 120);
    assert(t.logs.described == 1);
}

@("Evaluation.reclock: before the lease, the clock the lease and the outline read by")
unittest
{
    import domain.index.test_store : storeOf;

    auto t = TestEvaluation([DocumentId(1): storeOf(10)]);
    t.evaluation.reclock(DocumentId(1), LogClock.zoned(120), "setTimeZone");
    assert(t.logs.opened.length == 0);
    const clock = t.evaluation.outline(DocumentId(1), "timeZone").clock;
    assert(t.evaluation.of(DocumentId(1), "count").reading.clock == clock);
}

@("Evaluation.of: the opener's error as it is, named by the operation that asked")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import std.exception : collectException;

    auto t = TestEvaluation([DocumentId(1): storeOf(10)]);
    auto e = collectException!CoreException(t.evaluation.of(DocumentId(7), "where"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "where", e.error.where);
    assert(e.error.hint == "open it");
}

@("Evaluation: one snapshot of a log for every operation of an evaluation, a longer one for the next")
unittest
{
    import domain.index.test_store : numberedLines, scanRest, storeOf, TestSource;
    import log_algebra.operations : all;
    import log_algebra.record_node : RecordNode;
    import log_algebra.log_source : Direction, noLimit;
    import log_algebra.predicate : Predicate;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    auto source = new TestSource(numberedLines(0, 20));
    auto store = storeOf(source);
    auto early = TestEvaluation([DocumentId(1): store]);
    const before = all(early.evaluation, DocumentId(1));
    assert(before.value.reading.snapshot == 20);
    source.write(numberedLines(20, 50)); // the log grows
    scanRest(store);
    assert(all(early.evaluation, DocumentId(1)).value.reading.snapshot == 20, "the same snapshot");
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const found = early.evaluation.of(DocumentId(1), "where").scanTree(
        RecordNode.where(RecordNode.of(before.value), sevens), null, noLimit, Direction.forward, "where");
    assert(found.reading.snapshot == 20 && found.numbers.array == [0, 7, 14]);
    auto later = TestEvaluation([DocumentId(1): store]);
    assert(all(later.evaluation, DocumentId(1)).value.reading.snapshot == 50);
}

@("Evaluation.release: the logs are let go; the next of reads each as it is by then")
unittest
{
    import domain.index.test_store : numberedLines, scanRest, storeOf, TestSource;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import std.exception : collectException;

    auto source = new TestSource(numberedLines(0, 20));
    auto store = storeOf(source);
    auto t = TestEvaluation([DocumentId(1): store]);
    t.evaluation.reclock(DocumentId(1), LogClock.zoned(120), "setTimeZone");
    auto early = t.evaluation.of(DocumentId(1), "count");
    source.write(numberedLines(20, 50));
    scanRest(store);
    t.evaluation.release();
    assert(t.logs.opened == [DocumentId(1): size_t(1)], "nothing is leased by letting go");
    auto later = t.evaluation.of(DocumentId(1), "count");
    assert(later.reading.snapshot == 50 && t.logs.opened == [DocumentId(1): size_t(2)]);
    assert(later.reading.clock.zoneMinutes == 120, "the clock given stays");
    auto e = collectException!CoreException(early.reading);
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed, "the source given before is closed");
}

@("Evaluation.release: a log is described anew after it; the clock given stays")
unittest
{
    import domain.index.test_store : storeOf;

    auto t = TestEvaluation([DocumentId(1): storeOf(10), DocumentId(2): storeOf(10)]);
    t.evaluation.reclock(DocumentId(2), LogClock.zoned(120), "setTimeZone");
    t.evaluation.outline(DocumentId(1), "columns");
    t.evaluation.outline(DocumentId(2), "columns");
    // what the log is may change while the program waits: its columns and clock are asked again
    t.logs.clocks[DocumentId(1)] = LogClock.zoned(60);
    t.logs.clocks[DocumentId(2)] = LogClock.zoned(60);
    t.evaluation.release();
    assert(t.evaluation.outline(DocumentId(1), "timeZone").clock.zoneMinutes == 60);
    assert(t.evaluation.outline(DocumentId(2), "timeZone").clock.zoneMinutes == 120, "the clock given stays");
    assert(t.logs.described == 4);
}

@("Evaluation.release: a log read anew since is closed: what was found of it no longer holds")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import std.exception : collectException;

    auto t = TestEvaluation([DocumentId(1): storeOf(10), DocumentId(2): storeOf(10)]);
    t.evaluation.of(DocumentId(1), "count");
    t.evaluation.release();
    t.logs.readAnew(DocumentId(1));
    t.logs.readAnew(DocumentId(2));
    auto e = collectException!CoreException(t.evaluation.of(DocumentId(1), "where"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "where", "read before");
    assert(t.evaluation.of(DocumentId(2), "where").reading.snapshot == 10, "one not read before is taken as it is");
}

@("Evaluation.close: its logs let go are closed, for the operation that asks; again: nothing")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_source : Direction, noLimit;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.record_node : RecordNode;
    import std.exception : collectException;

    auto t = TestEvaluation([DocumentId(1): storeOf(10)]);
    auto log = t.evaluation.of(DocumentId(1), "all");
    const base = ComputedRecords(log.reading);
    t.evaluation.close();
    t.evaluation.close();
    auto e = collectException!CoreException(t.evaluation.of(DocumentId(1), "first"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "first");
    e = collectException!CoreException(log.scanTree(RecordNode.of(base), null, noLimit, Direction.forward, "last"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "last");
    assert(t.logs.opened == [DocumentId(1): size_t(1)], "not opened again");
}
