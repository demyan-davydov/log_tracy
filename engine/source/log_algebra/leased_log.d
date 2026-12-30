//! A log of domain as the record sets see it (LogSource): the records of a lease taken for one
//! evaluation, scanned in parallel blocks (domain/index/match_scan) on the pool the evaluation
//! is given, and read by time (domain/time_search, domain/index/time_scan). The lease and the
//! generation of its log are taken together by the caller, on the thread of the store (as
//! mcp/logs.InvestigationLogs.lease does): the lease can't tell its generation. It reads by the time
//! summary of the log as far as it is built (the passes of a file build it as they load it): without
//! it a read by time reads every record. Its
//! length is the snapshot of the evaluation, its first record the first of every read: a set made
//! before the head of a stream went is cut by it.
module log_algebra.leased_log;

import domain.index.match_scan : ScanProgress;
import domain.index.match_scan : scanBlockLength;
import domain.index.record_store : Records, RecordsLease;
import domain.time_column : TimeColumn;
import domain.time_search : TimeInterval, TimeSearch;
import log_algebra.clock : axisClock, LogClock;
import log_algebra.computed_records : ComputedRecords, heldBy;
import log_algebra.core_error : CoreException;
import log_algebra.log_ref : LogReading, LogRef;
import log_algebra.node_scan : NodeScanEnv;
import log_algebra.tree_cache : TreeCache;
import log_algebra.record_node : RecordNode;
import log_algebra.key : CompiledKey, KeyKind;
import log_algebra.grouping : CompiledGrouping;
import log_algebra.log_source : CelledGroups, Direction, GroupKeep, KeyAt, KeyedPlaces, KeyedTime, LogSource, TextsRead, TreeCount, MarkedRecord, MarkedRecords, RecordGroup, RecordGroups,
    RecordRow, StepCount, TimeCounts, TimedRecord, TimeExtent;
import log_core.log_message : LogMessage;
import log_algebra.table : Cell;
import utils.key_table : KeyTable;
import log_algebra.utils.place_values : MessagePlaces;
import log_algebra.numbers : RecordNumbers;
import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo;
import log_core.log_message : TimeKind;
import std.parallelism : TaskPool;
import utils.parallel_scan : ScanTurns;

// What a block of LogSource.group folds into: its keys (KeyTable, its memory its own, numbered
// in the block), the bytes of the key of a record, how many have none (the group of each
// position is written in the caller's array, not here)
private struct GroupFold
{
    import log_core.column_key : KeyBytes;

    KeyTable!() table;
    KeyBytes key; // of the record being folded: a buffer reused
    size_t keylessCount;
}

// What a block of LogSource.mark or keyedTimesOf folds into: its keys (numbered in the block),
// the bytes of the key of a record, its rows
private struct KeyedFold(Row)
{
    import log_core.column_key : KeyBytes;

    KeyTable!() table;
    KeyBytes key; // of the record being folded: a buffer reused
    Row[] rows;
}

// The keys a block of placesOfKeys came to, those alone (a block meets few of many), with their records and places
private struct BlockPlaces
{
    uint[] keys; // the numbers of the keys, in the order the block met them
    MessagePlaces[] places; // of each of `keys`
    uint[][] records; // of each of `keys`, in order
    private uint[] _slots; // a table by open addressing: of a key, 1 + its place in `keys`; 0 empty
    private uint _shift; // 32 less the bits of the table's length

    // The place of the key numbered `key` in `keys`, its places and records made when it is first met; `keyCount`:
    // the keys there are, to size the table once (a block meets at most scanBlockLength of them)
    size_t at(uint key, size_t keyCount)
    {
        if (_slots.length == 0)
        {
            const most = keyCount < scanBlockLength ? keyCount : scanBlockLength;
            uint bits = 1;
            while ((size_t(1) << bits) < 2 * most)
                ++bits;
            _slots = new uint[size_t(1) << bits];
            _shift = 32 - bits;
        }
        const mask = _slots.length - 1;
        for (size_t slot = (key * 0x9E3779B1u) >> _shift;; slot = (slot + 1) & mask)
        {
            if (_slots[slot] == 0)
            {
                keys ~= key;
                places ~= MessagePlaces.init;
                records ~= null;
                _slots[slot] = cast(uint) keys.length;
                return keys.length - 1;
            }
            if (keys[_slots[slot] - 1] == key)
                return _slots[slot] - 1;
        }
    }
}

// What a block of keysAt folds into: the bytes of the key of a record (a buffer reused), the bytes of the keys it read
private struct KeysAtFold
{
    import log_core.column_key : KeyBytes;

    KeyBytes key;
    size_t bytes;
}

// What a block of placesOfKeys folds into: the bytes of the key of a record (a buffer reused), the keys it met
private struct KeyedPlacesFold
{
    import log_core.column_key : KeyBytes;

    KeyBytes key;
    BlockPlaces keys;
}

// Merges the keys of a block into `all` (blocks in order); returns the number in `all` of each
// key of the block, in `map` (grown if short, reused block after block)
private const(uint)[] mergedKeys(ref KeyTable!() all, ref const KeyTable!() block, ref uint[] map) nothrow
{
    if (map.length < block.length)
        map.length = block.length;
    all.merge(block, map[0 .. block.length]);
    return map[0 .. block.length];
}

//! How much a pass over the records of a set has built so far: what its caller may weigh (the
//! engine keeps no limit of its own)
struct PassGrowth
{
    string where; //!< the operation of the script the pass is of
    size_t groups; //!< the keys or the steps of time it has found; 0 for a pass of no groups
    //! of what it has built since it began, or is about to build at once (before its fold, after it): a rough count,
    //! the room of its arrays and tables
    size_t bytes;
    bool ofRecords; //!< `bytes` are what it keeps a record of its set, told before it reads one
}

//! What an evaluation scans with: given by its caller, the same for all its logs
struct ScanResources
{
    TaskPool pool; //!< the threads of the scans: required unless `turns` give them, no shared pool by default
    ScanProgress progress; //!< counts the records read by every scan of the evaluation (one read twice, twice; not a share of a base); may be null
    bool delegate() cancelled; //!< called from many threads; once true, it stays true; null: never
    //! told the growth of a pass that builds a value a record or a group (groups, times, marks, rows)
    //! after each block it merges, on the thread that runs the pass, one pass at a time; false
    //! stops the pass as a cancel does. A pass may tell it before its fold what it is about to take, and
    //! after it what it is about to make (LogSource.group): false then stops it before it takes it; the
    //! room another pass takes at once (`reserve`) is counted from its first block on. Null: no one weighs it
    bool delegate(in PassGrowth growth) grown;
    //! the turns the scans of the evaluation run in, a portion each, on the pool of the turn (`pool` is not used):
    //! the scans of AI agents take turns (mcp/agent_scans). Null: no turns, the scans run on `pool` in one go
    ScanTurns turns;
    shared(size_t)* decodes; //!< counts the records the trees of the evaluation decode, for a test; null: none
}

// The bytes `array` holds room for: its capacity, else its length (a slice of another's memory)
private size_t roomBytes(T)(const(T)[] array) nothrow
{
    const room = array.capacity;
    return (room > array.length ? room : array.length) * T.sizeof;
}

//! @brief The records of a lease of a log, for one evaluation
final class LeasedLog : LogSource
{
    private RecordsLease _lease;
    private ScanResources _resources;
    // Its log, clock (read as its time column) and growing when leased; the snapshot and the first
    // record are the lease's (readingOf)
    private LogReading _reading;
    private bool _closed;

    //! @param clock - of the log: one of no reading reads as its first Time column (LogClock.of)
    //! @throws CoreException (internal) for a log of more records than a record number holds
    this(LogRef log, RecordsLease lease, ScanResources resources, LogClock clock = LogClock.init)
    in (resources.pool !is null || resources.turns !is null, "a pool of its own: no shared one by default")
    {
        import log_algebra.core_error : internalFault;
        import log_core.column_lookup : firstTimeColumn;

        if (lease.records.length > uint.max)
            throw internalFault("log", "the log has more records than the record sets can number");
        _lease = lease;
        _resources = resources;
        _reading = LogReading(log, lease.records.length, axisClock(clock, lease.records.columns), lease.records.growing);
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
        return readingOf(_lease.records);
    }

    override void stopIfCancelled(string where) const
    {
        import log_algebra.core_error : cancelled;

        if (_resources.cancelled !is null && _resources.cancelled())
            throw cancelled(where);
    }

    override void willBuild(string where, size_t bytes)
    {
        checkOpen(where);
        if (!grown(where, 0, bytes))
            throw stoppedReading(_lease.records, where);
    }

    // The reading of `records` of the lease
    private LogReading readingOf(const Records records) const pure nothrow @nogc
    {
        LogReading reading = _reading;
        reading.snapshot = records.length;
        reading.first = records.first;
        return reading;
    }

    override void reclock(LogClock clock)
    {
        checkOpen("log");
        _reading.clock = axisClock(clock, _lease.records.columns);
    }

    override const(ColumnInfo)[] columns() const
    {
        checkOpen("log");
        return _lease.records.columns;
    }

    override TextsRead textsOf(size_t records) const
    {
        checkOpen("log");
        const all = _lease.records;
        // Told only where a text may change: elsewhere the end is where the split came to, past bytes of no record or the
        // parts of a message not whole yet, and moves with no text changed. Of records all gone from the head there is no text
        return TextsRead(all.decoding, all.mayBeUnfinished && records > all.first ? all.endBefore(records) : 0);
    }

    override bool settled(size_t records) const
    {
        checkOpen("log");
        return records < _lease.records.length || !_lease.records.lastUnfinished;
    }

    //! @throws CoreException (logClosed) once closed
    private void checkOpen(string where) const
    {
        import log_algebra.core_error : logClosed;

        if (_closed)
            throw logClosed(where, "the log was let go by its evaluation", "evaluate again");
    }

    override ComputedRecords scanTree(const RecordNode tree, TreeCache cache, size_t limit, Direction direction,
        string where)
    {
        import log_algebra.node_scan : runNode;

        checkOpen(where);
        auto lease = _lease; // its own count of the store, while the blocks read
        const records = lease.records;
        auto env = treeEnv(records);
        ComputedRecords found;
        if (!runNode(env, tree, readingOf(records), records.columns, cache is null ? new TreeCache : cache, limit,
                direction, where, found))
            throw stoppedReading(records, where);
        return found;
    }

    override TreeCount countTree(const RecordNode tree, TreeCache cache, string where)
    {
        import log_algebra.node_scan : countRun;

        checkOpen(where);
        auto lease = _lease;
        const records = lease.records;
        auto env = treeEnv(records);
        TreeCount found;
        if (!countRun(env, tree, readingOf(records), records.columns, cache is null ? new TreeCache : cache, where,
                found.count, found.reading))
            throw stoppedReading(records, where);
        return found;
    }

    // What a tree is run on: the records, and the means of this log's scans
    private NodeScanEnv treeEnv(const Records records)
    {
        auto env = NodeScanEnv(cast() records, stopOf, _resources.pool, _resources.progress, _resources.turns);
        env.decodes = _resources.decodes;
        return env;
    }

    override ComputedRecords inTimes(const ComputedRecords base, const(TimeInterval)[] intervals, string where)
    {
        import domain.index.time_scan : foldTimes;
        import log_algebra.log_ref : sharedReading;
        import log_algebra.numbers : RecordNumbers, Run;
        import N = log_algebra.numbers;
        import std.exception : assumeUnique;

        checkOpen(where);
        checkWindows(intervals, where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(base.reading, readingOf(records), where);
        const numbers = heldBy(base.numbers, reading);
        Run[] sureRuns, checkRuns; // each in order: the runs of spanRuns are
        foreach (run; searchOf(records, where).spanRuns(intervals, sampledBy(records, where)))
        {
            const end = run.end < reading.snapshot ? run.end : reading.snapshot;
            if (run.begin < end)
                (run.sure ? sureRuns : checkRuns) ~= Run(cast(uint) run.begin, cast(uint)(end - 1));
        }
        const sure = RecordNumbers.ofRuns(sureRuns);
        const inSure = N.intersect(numbers, sure);
        const toCheck = N.subtract(N.intersect(numbers, RecordNumbers.ofRuns(checkRuns)), sure);
        bool inside(long ns)
        {
            import std.range : assumeSorted;

            auto after = intervals.assumeSorted!((a, b) => a.last < b.last).upperBound(TimeInterval(0, ns - 1));
            return !after.empty && after.front.first <= ns && ns <= after.front.last;
        }

        uint[] found;
        if (!foldTimes!(uint[])(records, 0, toCheck.length, scanBlockLength, (size_t p) => cast(size_t) toCheck.at(p),
                (ref uint[] acc, size_t record, long ns) {
                    if (inside(ns))
                        acc ~= cast(uint) record;
                }, stopOf, (size_t, ref uint[] acc) { found ~= acc; return true; }, _resources.pool,
                _resources.progress, _resources.turns))
            throw stoppedReading(records, where);
        return ComputedRecords(reading, N.unite(inSure, RecordNumbers.ofSorted(assumeUnique(found))));
    }

    // @throws CoreException (internal) for windows not in order and apart, or one reversed:
    // a fault of the operation that made them (the search and the check of the times rely on it)
    private static void checkWindows(const(TimeInterval)[] intervals, string where)
    {
        import log_algebra.core_error : internalFault;

        foreach (i, interval; intervals)
            if (interval.first > interval.last || (i > 0 && interval.first <= intervals[i - 1].last))
                throw internalFault(where, "windows of time not in order and apart");
    }

    override TimedRecord[] timesOf(const ComputedRecords set, string where)
    {
        import domain.index.time_scan : foldTimes;
        import log_algebra.log_ref : sharedReading;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        searchOf(records, where); // a log without a time column
        const numbers = heldBy(set.numbers, reading);
        TimedRecord[] times;
        times.reserve(numbers.length);
        if (!foldTimes!(TimedRecord[])(records, 0, numbers.length, scanBlockLength,
                (size_t p) => cast(size_t) numbers.at(p),
                (ref TimedRecord[] acc, size_t record, long ns) {
                    if (acc.capacity == 0)
                        acc.reserve(scanBlockLength);
                    acc ~= TimedRecord(cast(uint) record, ns);
                }, stopOf, (size_t, ref TimedRecord[] acc) {
                    times ~= acc;
                    return grown(where, 0, roomBytes(times));
                }, _resources.pool, _resources.progress, _resources.turns))
            throw stoppedReading(records, where);
        return times;
    }

    override MarkedRecords mark(const ComputedRecords base, const(LogFilter!wchar)[] filters, const CompiledKey key,
        ref KeyTable!() keys, string where)
    {
        import domain.index.record_fold : foldRecords;
        import log_algebra.core_error : internalFault;
        import log_algebra.log_ref : sharedReading;
        import log_core.log_message : LogMessage;
        import std.algorithm.searching : any;

        if (filters.length > 32)
            throw internalFault(where, "more than 32 filters to mark records by");
        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(base.reading, readingOf(records), where);
        const numbers = heldBy(base.numbers, reading);
        const time = AxisTime.of(records.columns);
        MarkedRecord[] rows;
        uint[] map;
        const unkeyed = key.kind == KeyKind.none;
        if (!foldRecords!(KeyedFold!MarkedRecord)(records, 0, numbers.length,
                (size_t p) => cast(size_t) numbers.at(p),
                (ref KeyedFold!MarkedRecord acc, size_t record, ref const(LogMessage!wchar) msg) {
                    uint matched;
                    foreach (i, filter; filters)
                        if (filter.matches(msg))
                            matched |= 1u << i;
                    if (matched == 0)
                        return;
                    MarkedRecord row;
                    row.record = cast(uint) record;
                    row.matched = matched;
                    if (unkeyed) // one key for all, 0: no table of keys
                        row.openKeyed = row.closeKeyed = true;
                    else
                    {
                        bool fresh;
                        row.openKeyed = key.openBytes(msg, acc.key);
                        if (row.openKeyed)
                            row.openKey = acc.table.add(acc.key.bytes, record, fresh);
                        row.closeKeyed = key.closeBytes(msg, acc.key);
                        if (row.closeKeyed)
                            row.closeKey = acc.table.add(acc.key.bytes, record, fresh);
                    }
                    row.timed = time.timeOf(msg, row.ns);
                    acc.rows ~= row;
                }, stopOf,
                (size_t, ref KeyedFold!MarkedRecord acc) {
                    const ids = mergedKeys(keys, acc.table, map);
                    foreach (ref row; unkeyed ? null : acc.rows) // the numbers of the block in keys
                    {
                        if (row.openKeyed)
                            row.openKey = ids[row.openKey];
                        if (row.closeKeyed)
                            row.closeKey = ids[row.closeKey];
                    }
                    rows ~= acc.rows;
                    return grown(where, 0, roomBytes(rows) + roomBytes(map) + keys.memoryBytes);
                }, _resources.pool, _resources.progress, _resources.turns,
                key.needsPayload || filters.any!(f => f.needsPayload)))
            throw stoppedReading(records, where);
        return MarkedRecords(reading, rows);
    }

    override RecordGroups group(const ComputedRecords set, const CompiledGrouping grouping, GroupKeep keep,
        string where, scope CelledGroups celled = null)
    {
        import domain.index.record_fold : foldRecordsAt;
        import log_algebra.cells : keyCells, keyCellsWeight;
        import log_algebra.grouping : GroupMark;
        import log_algebra.log_ref : sharedReading;
        import log_algebra.numbers : RecordNumbers;
        import log_core.log_message : LogMessage;
        import std.array : uninitializedArray;
        import std.exception : assumeUnique;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        const numbers = heldBy(set.numbers, reading);
        const withRecords = keep == GroupKeep.records;
        // What it is about to take, before it takes it: a set too big is refused unread
        if (withRecords && !grown(where, 0, numbers.length * uint.sizeof, true))
            throw stoppedReading(records, where);
        // The group of each position: a block writes its own positions with the numbers of its keys, its merge
        // turns them into those of `all`; a record not decoded keeps its mark
        uint[] groupAt;
        if (withRecords)
        {
            groupAt = uninitializedArray!(uint[])(numbers.length);
            groupAt[] = GroupMark.undecoded;
        }
        KeyTable!() all; // numbered by first records: blocks merge in order, keys numbered as they come
        uint[] map; // the numbers in `all` of the keys of a block; reused
        size_t keylessCount;
        size_t merged = 0; // the positions merged so far: where the part of the next block begins
        if (!foldRecordsAt!GroupFold(records, 0, numbers.length, (size_t p) => cast(size_t) numbers.at(p),
                (ref GroupFold acc, size_t position, size_t record, ref const(LogMessage!wchar) msg) {
                    if (!grouping.keyOf(msg, acc.key))
                    {
                        ++acc.keylessCount;
                        if (withRecords)
                            groupAt[position] = GroupMark.noKey;
                        return;
                    }
                    bool fresh;
                    const id = acc.table.add(acc.key.bytes, record, fresh);
                    if (withRecords)
                        groupAt[position] = id;
                }, stopOf,
                (size_t done, ref GroupFold acc) {
                    const ids = mergedKeys(all, acc.table, map);
                    assert(all.length <= GroupMark.undecoded, "a number of a group taken for a mark");
                    if (withRecords)
                        foreach (ref g; groupAt[merged .. done]) // its part in the numbers of all
                            if (g < GroupMark.undecoded)
                                g = ids[g];
                    merged = done;
                    keylessCount += acc.keylessCount;
                    return grown(where, all.length, all.memoryBytes + roomBytes(map) + roomBytes(groupAt));
                }, _resources.pool, _resources.progress, _resources.turns, grouping.needsPayload))
            throw stoppedReading(records, where);
        auto groups = new RecordGroup[all.length];
        foreach (i, ref g; groups)
            g = RecordGroup(all.count(cast(uint) i), cast(uint) all.first(cast(uint) i), all.bytes(cast(uint) i).length);
        // The cells of the groups chosen, read back from the bytes of their keys while the keys are here: weighed
        // before they are made
        const chosen = celled is null ? null : celled(groups);
        void eachChosen(scope void delegate(uint id) visit) // all of them, with no choice
        {
            if (celled is null)
                foreach (i; 0 .. groups.length)
                    visit(cast(uint) i);
            else
                foreach (id; chosen)
                {
                    assert(id < groups.length, "a group chosen that is not there");
                    visit(id);
                }
        }

        size_t cellBytes;
        eachChosen((uint id) { cellBytes += keyCellsWeight(grouping.fields.length, all.bytes(id).length); });
        if (!grown(where, all.length, all.memoryBytes + roomBytes(map) + roomBytes(groupAt) + roomBytes(groups)
                + cellBytes))
            throw stoppedReading(records, where);
        eachChosen((uint id) { groups[id].cells = keyCells(all.bytes(id)); });
        return RecordGroups(reading, groups, keylessCount, withRecords ? numbers : RecordNumbers.init,
            assumeUnique(groupAt));
    }

    override TimeCounts timeCounts(const ComputedRecords set, long step, long origin, string where)
    in (step > 0)
    {
        import domain.index.time_scan : foldTimes;
        import log_algebra.log_ref : sharedReading;
        import utils.group_table : Group, GroupTable;
        import utils.time_steps : stepOf;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        searchOf(records, where); // a log without a time column
        const numbers = heldBy(set.numbers, reading);
        GroupTable all;
        if (!foldTimes!GroupTable(records, 0, numbers.length, scanBlockLength, (size_t p) => cast(size_t) numbers.at(p),
                (ref GroupTable acc, size_t record, long ns) { acc.add(cast(ulong) stepOf(ns, origin, step), record); },
                stopOf, (size_t, ref GroupTable acc) {
                    all.merge(acc);
                    return grown(where, all.length, all.memoryBytes);
                }, _resources.pool, _resources.progress, _resources.turns))
            throw stoppedReading(records, where);
        auto steps = new StepCount[all.length];
        foreach (i, ref g; all.select(all.length,
                (ref const Group a, ref const Group b) => cast(long) a.key < cast(long) b.key))
            steps[i] = StepCount(cast(long) g.key, g.count);
        return TimeCounts(reading, steps, numbers.length - all.items);
    }

    override RecordRow[] rowsOf(const ComputedRecords set,
        scope immutable(Cell)[] delegate(ref const(LogMessage!wchar) msg) rowOf, string where)
    {
        import domain.index.record_fold : foldRecords;
        import log_algebra.log_ref : sharedReading;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        const numbers = heldBy(set.numbers, reading);
        RecordRow[] rows;
        rows.reserve(numbers.length);
        size_t cellBytes; // of the cells of the rows: their texts not counted
        // With the payload: what `rowOf` reads isn't known here
        if (!foldRecords!(RecordRow[])(records, 0, numbers.length, (size_t p) => cast(size_t) numbers.at(p),
                (ref RecordRow[] acc, size_t record, ref const(LogMessage!wchar) msg) {
                    if (acc.capacity == 0) // a block at once: not one allocation a record from every thread
                        acc.reserve(scanBlockLength);
                    acc ~= RecordRow(cast(uint) record, rowOf(msg));
                }, stopOf, (size_t, ref RecordRow[] acc) {
                    foreach (ref row; acc)
                        cellBytes += row.cells.length * Cell.sizeof;
                    rows ~= acc;
                    return grown(where, 0, roomBytes(rows) + cellBytes);
                }, _resources.pool, _resources.progress, _resources.turns))
            throw stoppedReading(records, where);
        return rows;
    }

    override KeyedPlaces[] placesOfKeys(const ComputedRecords set, const CompiledGrouping grouping,
        const(immutable(ubyte)[])[] keys, size_t budget, string where)
    {
        import core.atomic : atomicLoad, atomicStore;
        import domain.index.record_fold : foldRecordsAt;
        import log_algebra.log_ref : sharedReading;
        import log_core.column_key : messageText;
        import log_core.log_message : LogMessage;
        import std.exception : assumeUnique;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        const numbers = heldBy(set.numbers, reading);
        KeyTable!() asked; // the keys, numbered by their order; looked into from every thread, added to no more
        foreach (i, key; keys)
        {
            bool fresh;
            asked.add(key, i, fresh);
            assert(fresh, "a key asked twice");
        }
        // The keys kept: the first `kept`; the blocks skip the others. Lowered by the merges alone, on one thread
        shared size_t kept = keys.length;
        auto numbersOf = new uint[][keys.length];
        auto summed = new MessagePlaces[keys.length];
        auto bytesOf = new size_t[keys.length]; // of each key: 4 bytes a record, its places
        size_t keptBytes; // of the keys kept
        // What the pass builds besides them, weighed with them against the budget as its growth tells it
        const besides = asked.memoryBytes + roomBytes(numbersOf) + roomBytes(summed) + roomBytes(bytesOf);
        // With the payload, whatever the grouping needs: the places are of the text of the records
        if (!foldRecordsAt!KeyedPlacesFold(records, 0, numbers.length, (size_t p) => cast(size_t) numbers.at(p),
                (ref KeyedPlacesFold acc, size_t position, size_t record, ref const(LogMessage!wchar) msg) {
                    uint id;
                    if (!grouping.keyOf(msg, acc.key) || !asked.find(acc.key.bytes, id) || id >= atomicLoad(kept))
                        return;
                    const k = acc.keys.at(id, keys.length);
                    acc.keys.places[k].add(messageText(msg));
                    acc.keys.records[k] ~= cast(uint) record;
                }, stopOf,
                (size_t done, ref KeyedPlacesFold acc) {
                    size_t limit = atomicLoad(kept);
                    foreach (k, id; acc.keys.keys)
                    {
                        if (id >= limit)
                            continue;
                        numbersOf[id] ~= acc.keys.records[k];
                        if (summed[id].empty)
                        {
                            summed[id] = acc.keys.places[k]; // taken, not copied: a merged block is used no more
                            acc.keys.places[k] = MessagePlaces.init;
                        }
                        else
                            summed[id].add(acc.keys.places[k]);
                        const bytes = numbersOf[id].length * uint.sizeof + summed[id].memoryBytes;
                        keptBytes += bytes - bytesOf[id];
                        bytesOf[id] = bytes;
                    }
                    while (limit > 1 && keptBytes + besides > budget) // the last keys left out, the first one kept
                    {
                        --limit;
                        keptBytes -= bytesOf[limit];
                        bytesOf[limit] = 0;
                        numbersOf[limit] = null;
                        summed[limit] = MessagePlaces.init;
                    }
                    atomicStore(kept, limit);
                    return grown(where, 0, keptBytes + besides);
                }, _resources.pool, _resources.progress, _resources.turns))
            throw stoppedReading(records, where);
        auto found = new KeyedPlaces[atomicLoad(kept)];
        foreach (i, ref one; found)
            one = KeyedPlaces(RecordNumbers.ofSorted(assumeUnique(numbersOf[i])), summed[i]);
        return found;
    }

    override KeyAt[] keysAt(const CompiledGrouping grouping, const(uint)[] records, string where)
    {
        import domain.index.record_fold : foldRecordsAt;
        import log_core.log_message : LogMessage;
        import std.algorithm.sorting : sort;

        checkOpen(where);
        auto lease = _lease;
        auto log = lease.records;
        // The records the log holds in order of their numbers, each with its place among those asked
        size_t[] order;
        foreach (i, r; records)
            if (r >= log.first && r < log.length)
                order ~= i;
        order.sort!((x, y) => records[x] < records[y]);
        auto keys = new KeyAt[records.length]; // a block writes the places of its own positions
        // Its weight with that of the second pass of a page: log_source.keyedRecordsWeight
        size_t bytes; // of the keys of the blocks merged
        if (!foldRecordsAt!KeysAtFold(log, 0, order.length, (size_t p) => cast(size_t) records[order[p]],
                (ref KeysAtFold acc, size_t position, size_t record, ref const(LogMessage!wchar) msg) {
                    if (!grouping.keyOf(msg, acc.key))
                        return;
                    keys[order[position]] = KeyAt(true, acc.key.bytes.idup);
                    acc.bytes += acc.key.bytes.length;
                }, stopOf, (size_t, ref KeysAtFold acc) {
                    bytes += acc.bytes;
                    return grown(where, 0, roomBytes(keys) + bytes);
                }, _resources.pool, _resources.progress, _resources.turns, grouping.needsPayload))
            throw stoppedReading(log, where);
        return keys;
    }

    override KeyedTime[] keyedTimesOf(const ComputedRecords set, const CompiledKey key, string where)
    {
        import domain.index.record_fold : foldRecords;
        import log_algebra.log_ref : sharedReading;
        import log_core.log_message : LogMessage;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        searchOf(records, where); // a log without a time column
        const numbers = heldBy(set.numbers, reading);
        const time = AxisTime.of(records.columns);
        KeyTable!() keys; // numbered by first records: blocks merge in order
        uint[] map;
        const unkeyed = key.kind == KeyKind.none;
        KeyedTime[] keyed;
        if (!foldRecords!(KeyedFold!KeyedTime)(records, 0, numbers.length, (size_t p) => cast(size_t) numbers.at(p),
                (ref KeyedFold!KeyedTime acc, size_t record, ref const(LogMessage!wchar) msg) {
                    long ns;
                    if (!time.timeOf(msg, ns))
                        return;
                    if (unkeyed) // one key for all, 0: no table of keys
                    {
                        acc.rows ~= KeyedTime(cast(uint) record, ns);
                        return;
                    }
                    if (!key.openBytes(msg, acc.key))
                        return;
                    bool fresh;
                    acc.rows ~= KeyedTime(cast(uint) record, ns, acc.table.add(acc.key.bytes, record, fresh));
                }, stopOf,
                (size_t, ref KeyedFold!KeyedTime acc) {
                    const ids = mergedKeys(keys, acc.table, map);
                    foreach (ref one; unkeyed ? null : acc.rows)
                        one.key = ids[one.key];
                    keyed ~= acc.rows;
                    return grown(where, 0, roomBytes(keyed) + roomBytes(map) + keys.memoryBytes);
                }, _resources.pool, _resources.progress, _resources.turns, key.needsPayload))
            throw stoppedReading(records, where);
        return keyed;
    }

    override bool inOrder(string where)
    {
        checkOpen(where);
        auto lease = _lease;
        const search = searchOf(lease.records, where);
        return search.summarized && search.inOrder(0, sampledBy(lease.records, where));
    }

    override bool edgeTime(const ComputedRecords set, Direction direction, out long ns, string where)
    {
        import domain.time_search : Edge;
        import log_algebra.log_ref : sharedReading;
        import log_algebra.numbers : Run;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        const search = searchOf(records, where);
        const numbers = heldBy(set.numbers, reading);
        const edge = direction == Direction.forward ? Edge.first : Edge.last;
        auto sampled = sampledBy(records, where);
        bool inRun(Run run)
        {
            return search.edgeTime(run.first, ulong(run.last) + 1, edge, ns, sampled);
        }

        if (numbers.byRuns)
        {
            if (direction == Direction.forward)
            {
                foreach (run; numbers.runs)
                    if (inRun(run))
                        return true;
            }
            else
                foreach_reverse (run; numbers.runs)
                    if (inRun(run))
                        return true;
            return false;
        }
        // Written out: each record read by its time alone
        const n = numbers.length;
        foreach (k; 0 .. n)
        {
            sampled();
            if (records.timeOf(numbers.at(direction == Direction.forward ? k : n - 1 - k), ns))
                return true;
        }
        return false;
    }

    override TimeExtent timeExtent(const ComputedRecords set, string where)
    {
        import domain.index.time_scan : foldTimes;
        import domain.index.time_summary : BlockSpan, TimeBlock;
        import domain.time_search : blocksOf;
        import log_algebra.log_ref : sharedReading;
        import log_algebra.summary_positions : PositionsLeft;

        checkOpen(where);
        auto lease = _lease;
        auto records = lease.records;
        const reading = sharedReading(set.reading, readingOf(records), where);
        const axis = axisOf(records, where, "the least and the most time is of logs with a Time column");
        const blocks = blocksOf(records, axis);
        const numbers = heldBy(set.numbers, reading);
        TimeBlock all; // of the least and the most time found: what else it counts means nothing
        void join(long min, long max)
        {
            all.add(min);
            all.add(max);
        }

        // The whole blocks of the summary within its runs by the summary, the records around them read
        const left = PositionsLeft.of(numbers, blocks, (BlockSpan span) {
            long min, max;
            if (blocks.extent(span, min, max))
                join(min, max);
        });
        if (!foldTimes!TimeBlock(records, 0, left.length, scanBlockLength,
                (size_t k) => cast(size_t) numbers.at(left.at(k)), (ref TimeBlock acc, size_t, long ns) { acc.add(ns); },
                stopOf, (size_t, ref TimeBlock acc) {
                    if (acc.timed != 0)
                        join(acc.min, acc.max);
                    return true;
                }, _resources.pool, _resources.progress, _resources.turns))
            throw stoppedReading(records, where);
        return TimeExtent(reading, all.timed != 0, all.min, all.max);
    }

    // The search by time of `records` on their axis, the first Time column
    // @throws CoreException (badArgument) for a log without one
    private static TimeSearch searchOf(Records records, string where)
    {
        return TimeSearch(records, axisOf(records, where, "relate by time only logs with a Time column"));
    }

    // The axis of `records`, their first Time column
    // @throws CoreException (badArgument) for a log without one, with `hint`
    private static TimeColumn axisOf(Records records, string where, string hint)
    {
        import domain.time_column : NoTimeColumn;
        import log_algebra.core_error : badArgument;

        TimeColumn column;
        if (TimeColumn.find(records.columns, "", column) != NoTimeColumn.none)
            throw badArgument(where, "the log has no time column", hint);
        return column;
    }

    // What a search calls before each record it reads: throws once cancelled or the log is gone
    private void delegate() sampledBy(Records records, string where)
    {
        return () {
            if (records.givesUp(stopOf))
                throw stoppedReading(records, where);
        };
    }

    // Tells the growth of the pass `where`; false: it has to stop (ScanResources.grown)
    private bool grown(string where, size_t groups, size_t bytes, bool ofRecords = false)
    {
        auto grown = _resources.grown;
        return grown is null || grown(PassGrowth(where, groups, bytes, ofRecords));
    }

    // Whether the evaluation was cancelled
    private bool delegate() stopOf() const
    {
        auto cancelled = _resources.cancelled;
        return cancelled is null ? () => false : cancelled;
    }
}

//! @returns the error of a read of `records` by the operation `where` stopped short
//!   (Records.givesUp): the log closed or lost, the room of its records needed, else cancelled.
//!   Of the evaluation, and of what reads its records after it (the answer of a program)
CoreException stoppedReading(const Records records, string where) nothrow
{
    import log_algebra.core_error : cancelled, logClosed, roomNeeded;

    if (records.lost || records.closing)
        return logClosed(where, "the log was closed or can't be read any more", "open it again");
    if (records.yields)
        return roomNeeded(where);
    return cancelled(where);
}

// The time of a decoded record on the axis of a log, its first Time column: read from the
// record decoded (reading the bytes again by Records.timeOf costs more; the same time, the
// contract of TimedFormat)
private struct AxisTime
{
    import domain.time_column : TimeColumn;
    import log_core.log_message : LogMessage;

    private TimeColumn _column;
    private bool _exists;

    static AxisTime of(const(ColumnInfo)[] columns)
    {
        import domain.time_column : NoTimeColumn;

        AxisTime time;
        time._exists = TimeColumn.find(columns, "", time._column) == NoTimeColumn.none;
        return time;
    }

    bool timeOf(scope ref const(LogMessage!wchar) msg, out long ns) const
    {
        return _exists && _column.timeOf(msg, ns);
    }
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : scanRest, storeOf, TestSource, numberedLines;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_source : noLimit;
    import std.exception : collectException;
    import log_algebra.numbers : RecordNumbers;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.interval_set : Interval;

    private immutable LogRef testLog = LogRef(DocumentId(1), 3);

    // The reading `reading` as values share it: of no clock (log_ref.sharedReading)
    private LogReading withoutClock(LogReading reading)
    {
        reading.clock = LogClock.init;
        return reading;
    }

    private SearchFilter sevens()
    {
        return SearchFilter.fromChips([SearchChip("seven")]);
    }

    // Whether a test cancels: an object, so that a delegate may hold it (a struct may move)
    private final class Cancel
    {
        shared bool on;
    }

    // What the passes of a test told of their growth; the report `refused` (from 0) is answered false
    private final class Growth
    {
        PassGrowth[] reports;
        size_t refused = size_t.max;

        bool tell(in PassGrowth growth)
        {
            reports ~= growth;
            return reports.length - 1 != refused;
        }

        // Whether the reports are of `where`, `count` of them, their bytes above 0 and never less
        bool told(string where, size_t count) const
        {
            foreach (i, ref r; reports)
                if (r.where != where || r.bytes == 0 || (i > 0 && r.bytes < reports[i - 1].bytes))
                    return false;
            return reports.length == count;
        }
    }

    // Records of more blocks than a scan of TestLog has in flight (12, on its 2 threads): of a scan that
    // stops at its first block some are never read, however its threads run
    private enum moreThanInFlight = 32 * scanBlockLength;

    // A log over `store`, scanned on a pool of its own; the pool is finished when the test ends
    private struct TestLog
    {
        TaskPool pool;
        ScanProgress progress;
        LeasedLog log;
        Cancel cancel;
        Growth growth;

        // A log scanned in portions, on the pool of `turns`
        this(RecordStore store, ScanTurns turns)
        {
            import core.atomic : atomicLoad;

            progress = new ScanProgress;
            auto flag = cancel = new Cancel;
            growth = new Growth;
            this.log = new LeasedLog(testLog, store.lease, ScanResources(null, progress, () => atomicLoad(flag.on),
                &growth.tell, turns));
        }

        this(RecordStore store, LogRef log = testLog)
        {
            import core.atomic : atomicLoad;

            pool = new TaskPool(2);
            progress = new ScanProgress;
            auto flag = cancel = new Cancel;
            growth = new Growth;
            this.log = new LeasedLog(log, store.lease, ScanResources(pool, progress, () => atomicLoad(flag.on),
                &growth.tell));
        }

        ~this()
        {
            if (pool !is null)
                pool.finish(true);
        }
    }

    // Every record of `log`, one run
    // The records of `base` with "seven" in their text
    private const(RecordNode) sevensOf(const ComputedRecords base)
    {
        return matchingOf(base, "seven");
    }

    private const(RecordNode) matchingOf(const ComputedRecords base, string text)
    {
        import log_algebra.predicate : Predicate;
        import utils.portable_regex : PortableRegex;

        return RecordNode.where(RecordNode.of(base), Predicate.matching(null, PortableRegex.parse(text, "")));
    }

    private const(RecordNode) matchingEvery(const ComputedRecords base)
    {
        return matchingOf(base, "00");
    }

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

    private CoreErrorKind errorOf(T)(lazy T action)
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

@("LeasedLog.reading: the clock given, read as the log's time column; growing as the log was when leased")
unittest
{
    import domain.index.test_store : scanRest;
    import formats.can.candump : CandumpFormat;
    import log_algebra.clock : LogClock;
    import log_core.log_message : TimeKind;

    auto source = new TestSource("(1.000000) can0 123#00\n");
    auto store = storeOf(source, new CandumpFormat());
    auto pool = new TaskPool(1);
    scope (exit)
        pool.finish(true);
    auto log = new LeasedLog(testLog, store.lease, ScanResources(pool), LogClock(TimeKind.None, 5));
    assert(log.reading.clock == LogClock(TimeKind.Absolute, 5) && !log.reading.growing);
    source.complete(false);
    assert(!log.reading.growing, "as when leased");
    assert(new LeasedLog(testLog, store.lease, ScanResources(pool)).reading.growing);
    assert(TestLog(storeOf(3)).log.reading.clock == LogClock.init, "no time column: none");
}

@("LeasedLog.textsOf: another once the last of the records got more text, or the log is decoded another way; not for new records")
unittest
{
    import domain.index.test_store : ContinuedLines, scanRest;

    auto source = new TestSource("10:00 a\n10:01 b\n");
    auto store = new RecordStore(source, new ContinuedLines);
    TextsRead now(size_t records) => TestLog(store).log.textsOf(records);
    scanRest(store, false);
    const one = now(1), two = now(2);
    assert(now(2) == two && one != two);
    source.write(" more\n");
    scanRest(store, false);
    const grown = now(2);
    assert(grown != two && now(1) == one, "the last one alone");
    source.write("10:02 c\n");
    scanRest(store, false);
    assert(now(2) == grown, "whole now, its text the same");
    store.replaceFormat(new ContinuedLines);
    assert(now(2) != grown && now(1) != one, "decoded another way");
}

@("LeasedLog.textsOf: the same while a log of whole records grows, whatever bytes wait at its end")
unittest
{
    import domain.index.test_store : scanRest;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : BuildV1;
    import std.array : replicate;

    BuildV1 r;
    const record = cast(string) r.bytes().idup;
    auto source = new TestSource(record ~ "x".replicate(1000));
    auto store = new RecordStore(source, new DltFormat());
    scanRest(store, false);
    const one = TestLog(store).log.textsOf(1);
    source.write(record);
    scanRest(store, false);
    assert(store.length == 2 && TestLog(store).log.textsOf(1) == one, "the split went past the record, its text is the same");
}

@("LeasedLog.settled: whether the last of the records is whole")
unittest
{
    import domain.index.test_store : ContinuedLines, scanRest;

    auto source = new TestSource("10:00 a\n10:01 b\n");
    auto store = new RecordStore(source, new ContinuedLines);
    scanRest(store, false);
    bool settled(size_t records) => TestLog(store).log.settled(records);
    assert(settled(0) && settled(1) && !settled(2));
    source.write("10:02 c\n");
    scanRest(store, false);
    assert(settled(2) && !settled(3));
    assert(TestLog(storeOf(3)).log.settled(3), "a line is whole");
}

@("LeasedLog.reclock: the reading by the clock given from then on, read as the log's time column")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_algebra.clock : LogClock;
    import log_core.log_message : TimeKind;

    auto store = storeOf(new TestSource("(1.000000) can0 123#00\n"), new CandumpFormat());
    auto pool = new TaskPool(1);
    scope (exit)
        pool.finish(true);
    auto log = new LeasedLog(testLog, store.lease, ScanResources(pool));
    const before = log.reading;
    log.reclock(LogClock.zoned(60));
    assert(log.reading.clock == LogClock.zoned(60).of(TimeKind.Absolute));
    assert(log.reading.snapshot == before.snapshot && log.reading.log == before.log, "the same reading otherwise");
}

version (unittest)
{
    import domain.index.test_store : canStore, canStoreUnsummarized, noTime;

    private enum long second = 1_000_000_000;

    private TimeInterval[] seconds(immutable(long)[] bounds...)
    {
        TimeInterval[] all;
        for (size_t i = 0; i + 1 < bounds.length; i += 2)
            all ~= TimeInterval(bounds[i] * second, bounds[i + 1] * second);
        return all;
    }
}

@("LeasedLog.inTimes: in order by the summary, the records found by search; those without a time left out")
unittest
{
    auto t = TestLog(canStore([1, 2, noTime, 4, 4, 6, 7]));
    const found = t.log.inTimes(allOf(t.log), seconds(2, 4), "range");
    assert(found.numbers.array == [1, 3, 4]);
    assert(t.progress.positions == 2, "only the block with a record of no time is checked");
    assert(t.log.inTimes(allOf(t.log), seconds(0, 1, 6, 9), "range").numbers.array == [0, 5, 6]);
}

@("LeasedLog.inTimes: out of order, or without the summary, every record of the runs checked: exact")
unittest
{
    auto unordered = TestLog(canStore([1, 9, 3, 4, 20, 21, 30, 31, 5, 6]));
    assert(unordered.log.inTimes(allOf(unordered.log), seconds(4, 6), "range").numbers.array == [3, 8, 9]);
    assert(unordered.log.inTimes(allOf(unordered.log), seconds(1, 1, 30, 30), "range").numbers.array == [0, 6]);
    auto sampled = TestLog(canStoreUnsummarized([1, 2, 4, 3, 5, 6, 7]));
    assert(sampled.log.inTimes(allOf(sampled.log), seconds(3, 4), "range").numbers.array == [2, 3],
        "a sample of 2 would take it in order");
}

@("LeasedLog.inTimes: out of order, only the blocks that cross a window and the records after them are read")
unittest
{
    double[] times;
    foreach (i; 0 .. 40_000)
        times ~= i;
    times[1] = 0; // out of order
    times[36_000] = 5; // in block 8
    auto t = TestLog(canStore(times, 4096));
    assert(t.log.inTimes(allOf(t.log), seconds(5, 6), "range").numbers.array == [5, 6, 36_000]);
    assert(t.progress.positions == 4096 + 4096 + (40_000 - 9 * 4096), "blocks 0 and 8 and the records after the blocks");
}

@("LeasedLog.inTimes: windows out of order, overlapping or reversed are a fault of the engine")
unittest
{
    auto t = TestLog(canStore([1, 2, 3]));
    foreach (bad; [seconds(3, 4, 1, 2), seconds(1, 3, 2, 4), seconds(2, 1)])
    {
        auto e = collectException!CoreException(t.log.inTimes(allOf(t.log), bad, "within"));
        assert(e !is null && e.error.kind == CoreErrorKind.internal && e.error.where == "within");
    }
    assert(t.log.inTimes(allOf(t.log), seconds(1, 1, 3, 3), "within").numbers.array == [0, 2]);
}

@("LeasedLog.inTimes: only the records of the base")
unittest
{
    auto t = TestLog(canStore([1, 2, 3, 4, 5, 6, 7]));
    auto base = ComputedRecords(t.log.reading, RecordNumbers.of([0, 2, 3, 6]));
    const found = t.log.inTimes(base, seconds(2, 5), "range");
    assert(found.numbers.array == [2, 3]);
    assert(t.log.inTimes(base, null, "range").numbers.empty);
}

@("LeasedLog.timesOf: the time of each record of a set that has one")
unittest
{
    auto t = TestLog(canStore([1, 2, noTime, 4]));
    const set = ComputedRecords(t.log.reading, RecordNumbers.of([0, 2, 3]));
    assert(t.log.timesOf(set, "around") == [TimedRecord(0, 1 * second), TimedRecord(3, 4 * second)]);
}

@("LeasedLog.inOrder: by the summary only; without it, not known: false")
unittest
{
    import domain.index.test_store : canStoreUnsummarized;

    assert(TestLog(canStore([1, 2, noTime, 2, 5])).log.inOrder("x"));
    assert(!TestLog(canStore([1, 3, 2, 5])).log.inOrder("x"));
    assert(!TestLog(canStoreUnsummarized([1, 2, 3])).log.inOrder("x"), "a sample would say in order");
}

@("LeasedLog.edgeTime: of the first or the last record of a set with a time, its numbers as runs or written out")
unittest
{
    auto t = TestLog(canStore([noTime, 3, 1, 5, noTime, 2, noTime]));
    const reading = t.log.reading;
    long time;
    bool at(const ComputedRecords set, Direction direction, long seconds)
    {
        return t.log.edgeTime(set, direction, time, "x") && time == seconds * second;
    }

    assert(at(allOf(t.log), Direction.forward, 3) && at(allOf(t.log), Direction.backward, 2));
    const runs = runsOf(reading, 2, 3, 6, 6);
    assert(at(runs, Direction.forward, 1) && at(runs, Direction.backward, 5), "a run without a time skipped");
    const written = ComputedRecords(reading, RecordNumbers.of([0, 2, 4, 5]));
    assert(at(written, Direction.forward, 1) && at(written, Direction.backward, 2));
    assert(!t.log.edgeTime(ComputedRecords(reading, RecordNumbers.of([0, 4, 6])), Direction.forward, time, "x"));
    assert(!t.log.edgeTime(ComputedRecords(reading), Direction.backward, time, "x"), "an empty set");
    LogReading shorter = reading;
    shorter.snapshot = 3;
    assert(at(runsOf(shorter, 0, 2), Direction.backward, 1), "below the snapshot of the set");
}

@("LeasedLog.timeExtent: the least and the most time of a set, not of its first and last record")
unittest
{
    auto t = TestLog(canStore([noTime, 3, 1, 5, noTime, 2, 9, noTime]));
    const reading = t.log.reading;
    bool extent(const ComputedRecords set, long min, long max)
    {
        const e = t.log.timeExtent(set, "x");
        return e.timed && e.min == min * second && e.max == max * second && e.reading == withoutClock(reading);
    }

    assert(extent(allOf(t.log), 1, 9));
    assert(extent(runsOf(reading, 1, 3, 5, 5), 1, 5), "runs cutting the blocks of the summary");
    assert(extent(runsOf(reading, 2, 5), 1, 5), "whole blocks of a run");
    assert(extent(ComputedRecords(reading, RecordNumbers.of([0, 3, 5])), 2, 5), "written out");
    assert(!t.log.timeExtent(ComputedRecords(reading, RecordNumbers.of([0, 4, 7])), "x").timed);
    assert(!t.log.timeExtent(ComputedRecords(reading), "x").timed, "an empty set");
    LogReading shorter = reading;
    shorter.snapshot = 3;
    const cut = t.log.timeExtent(runsOf(shorter, 0, 7), "x");
    assert(cut.timed && cut.min == 1 * second && cut.max == 3 * second && cut.reading.snapshot == 3,
        "below the snapshot of the set");
}

@("LeasedLog.timeExtent: by the summary however far behind the log, the records after it read")
unittest
{
    import domain.index.test_store : canLines, scanRest;

    auto source = new TestSource(canLines([4, 2, 6, 5]));
    auto store = canStore(source);
    source.write(canLines([noTime, 1, 8]));
    scanRest(store);
    assert(store.records.timeBlocks.length == 2, "the summary is behind");
    auto t = TestLog(store);
    const e = t.log.timeExtent(allOf(t.log), "x");
    assert(e.timed && e.min == 1 * second && e.max == 8 * second);
}

@("LeasedLog.timeExtent: whole blocks of the summary are not read; a record read of a lost file fails")
unittest
{
    import domain.index.test_store : canLines;

    auto source = new TestSource(canLines([4, 2, 6, 5, 7]));
    auto t = TestLog(canStore(source));
    source.lose();
    const e = t.log.timeExtent(runsOf(t.log.reading, 0, 3), "x");
    assert(e.timed && e.min == 2 * second && e.max == 6 * second, "by the blocks alone");
    assert(errorOf(t.log.timeExtent(allOf(t.log), "x")) == CoreErrorKind.logClosed, "the last record is read");
}

@("LeasedLog.timeExtent: of a log without a time column, of another generation, cancelled")
unittest
{
    auto t = TestLog(canStore([1, 2, 3]));
    LogReading anew = t.log.reading;
    ++anew.log.generation;
    assert(errorOf(t.log.timeExtent(ComputedRecords.allBelow(anew, 3), "x")) == CoreErrorKind.logClosed);
    t.cancel.on = true;
    assert(errorOf(t.log.timeExtent(ComputedRecords(t.log.reading, RecordNumbers.of([1])), "x"))
        == CoreErrorKind.cancelled, "a record read: the stop checked");
    auto plain = TestLog(storeOf(3));
    assert(errorOf(plain.log.timeExtent(allOf(plain.log), "x")) == CoreErrorKind.badArgument, "no time column");
}

@("LeasedLog.edgeTime: a set of another generation is of a log closed; cancelled as for a scan")
unittest
{
    auto t = TestLog(canStore([1, 2, 3]));
    LogReading anew = t.log.reading;
    ++anew.log.generation;
    long time;
    assert(errorOf(t.log.edgeTime(ComputedRecords.allBelow(anew, 3), Direction.forward, time, "x"))
        == CoreErrorKind.logClosed);
    t.cancel.on = true;
    assert(errorOf(t.log.edgeTime(ComputedRecords(t.log.reading, RecordNumbers.of([1])), Direction.forward, time,
        "x")) == CoreErrorKind.cancelled, "a record read: the stop checked");
}

version (unittest)
{
    import log_algebra.clock : LogClock;
    import log_algebra.grouping : compile, CompiledGrouping, GroupMark, Grouping, groupNumbers, keylessNumbers;

    // A grouping of plain lines by template or by the word "seven"
    private const(CompiledGrouping) groupingOf(LeasedLog log, Grouping grouping)
    {
        return compile(grouping, log.columns, log.reading.clock, "groupBy");
    }

    private string textOf(const imported!"log_algebra.table".Cell cell)
    {
        import std.sumtype : match;

        return cell.match!((string s) => s, _ => "?");
    }
}

@("LeasedLog.group: groups by their first records, the cells of the key read from it, the group of each position")
unittest
{
    auto t = TestLog(storeOf(3 * scanBlockLength)); // several blocks merged
    const groups = t.log.group(allOf(t.log), groupingOf(t.log, Grouping.byTemplate()), GroupKeep.records, "groupBy");
    assert(groups.reading == t.log.reading && groups.groups.length == 2 && groups.keyless == 0);
    const seven = groups.groups[0], plain = groups.groups[1];
    assert(seven.first == 0 && textOf(seven.cells[0]) == "line # seven", "record 0 is a seven");
    assert(plain.first == 1 && textOf(plain.cells[0]) == "line #");
    const n = 3 * scanBlockLength;
    assert(seven.count == (n + 6) / 7 && plain.count == n - seven.count);
    assert(groups.numbers.length == n && groups.groupAt.length == n);
    assert(groups.groupAt[0] == 0 && groups.groupAt[1] == 1 && groups.groupAt[7] == 0, "the group of each position");
    const numbers = groupNumbers(groups.numbers, groups.groupAt, groups.groups.length);
    assert(numbers[0].length == seven.count && numbers[0].at(1) == 7);
}

@("LeasedLog.group: a group is one over the blocks of the fold; groups numbered by their first records")
unittest
{
    import utils.portable_regex : PortableRegex;

    // Keys by tens of thousands: none below 10 000; 1 and 2 over the end of a block (16 384,
    // 32 768); 2, 3, 4 first met in a later block than the first
    const n = 3 * scanBlockLength;
    auto t = TestLog(storeOf(n));
    const byTens = groupingOf(t.log, Grouping.byExtract(PortableRegex.parse(`line (\d+)\d{4}`), 1));
    const groups = t.log.group(allOf(t.log), byTens, GroupKeep.records, "groupBy");
    assert(groups.keyless == 10_000 && groups.groups.length == 4);
    foreach (i, ref g; groups.groups)
    {
        import std.conv : to;

        assert(textOf(g.cells[0]) == (i + 1).to!string && g.first == (i + 1) * 10_000, "by their first records");
        assert(g.count == (i < 3 ? 10_000 : n - 40_000));
    }
    assert(groups.groupAt.length == n);
    foreach (k, g; groups.groupAt)
        assert(g == (k < 10_000 ? GroupMark.noKey : k / 10_000 - 1), "one number a group, in every block");
    const numbers = groupNumbers(groups.numbers, groups.groupAt, groups.groups.length);
    assert(numbers[1].length == 10_000 && numbers[1].at(0) == 20_000 && numbers[1].at(9_999) == 29_999);
}

@("LeasedLog.group: records without a key apart; without the records, the counts only")
unittest
{
    import utils.portable_regex : PortableRegex;

    auto t = TestLog(storeOf(30));
    const byWord = groupingOf(t.log, Grouping.byExtract(PortableRegex.parse(`(seven)`), 1));
    const groups = t.log.group(allOf(t.log), byWord, GroupKeep.records, "groupBy");
    assert(groups.groups.length == 1 && groups.groups[0].count == 5 && textOf(groups.groups[0].cells[0]) == "seven");
    const keyless = keylessNumbers(groups.numbers, groups.groupAt);
    assert(groups.keyless == 25 && keyless.length == 25 && keyless.at(0) == 1);
    assert(groupNumbers(groups.numbers, groups.groupAt, 1)[0].array == [0, 7, 14, 21, 28]);
    const counts = t.log.group(allOf(t.log), byWord, GroupKeep.counts, "distinct");
    assert(counts.groups.length == 1 && counts.groups[0].count == 5 && counts.keyless == 25);
    assert(counts.numbers.empty && counts.groupAt.length == 0, "no memory a record");
}

@("LeasedLog.group: a record that can't be decoded is of no group nor of those without a key, its position marked")
unittest
{
    import domain.index.test_store : unreadableStoreOf;
    import utils.portable_regex : PortableRegex;

    auto t = TestLog(unreadableStoreOf(30)); // 3, 13 and 23 unreadable
    const byWord = groupingOf(t.log, Grouping.byExtract(PortableRegex.parse(`(seven)`), 1));
    const groups = t.log.group(allOf(t.log), byWord, GroupKeep.records, "groupBy");
    assert(groups.groups.length == 1 && groups.groups[0].count == 5 && groups.keyless == 22, "30 - 5 - 3");
    foreach (p; [3, 13, 23])
        assert(groups.groupAt[p] == GroupMark.undecoded);
    const keyless = keylessNumbers(groups.numbers, groups.groupAt);
    assert(keyless.length == 22 && keyless.at(2) == 4, "1, 2, 4: the unreadable 3 left out");
    assert(groupNumbers(groups.numbers, groups.groupAt, 1)[0].array == [0, 7, 14, 21, 28]);
    const counts = t.log.group(allOf(t.log), byWord, GroupKeep.counts, "distinct");
    assert(counts.groups[0].count == 5 && counts.keyless == 22, "counted alike without the records");
}

@("LeasedLog.keysAt: the key of each record asked, in their order, over the blocks; a record not there none; its growth")
unittest
{
    const n = 3 * scanBlockLength;
    auto t = TestLog(storeOf(n)); // record r: "line r", "line r seven" if r is a multiple of 7
    const byTemplate = groupingOf(t.log, Grouping.byTemplate());
    const keys = t.log.keysAt(byTemplate, [uint(n - 1), 7, 1, 7 * 1000, 0, 2], "x");
    const seven = keys[4].bytes, plain = keys[2].bytes;
    assert(keys.length == 6 && seven != plain && plain.length > 0 && keys[1].bytes == seven
        && keys[3].bytes == seven && keys[5].bytes == plain);
    assert(keys[0].bytes == ((n - 1) % 7 ? plain : seven), "the last record, of the last block");
    foreach (k; keys)
        assert(k.found);
    assert(t.growth.reports.length > 0 && t.growth.reports[$ - 1].where == "x"
        && t.growth.reports[$ - 1].bytes >= 3 * seven.length + 3 * plain.length, "the bytes of the keys read told");
    const past = t.log.keysAt(byTemplate, [uint(1), uint(n + 5)], "x");
    assert(past[0].found && past[0].bytes == plain && !past[1].found, "a record not there: no key");
    assert(t.log.keysAt(byTemplate, null, "x").length == 0);
}

@("LeasedLog.placesOfKeys: the records and places of each key over the blocks, in the order of the keys")
unittest
{
    const n = 3 * scanBlockLength; // several blocks merged
    auto t = TestLog(storeOf(n));
    const byTemplate = groupingOf(t.log, Grouping.byTemplate());
    const groups = t.log.group(allOf(t.log), byTemplate, GroupKeep.records, "x");
    const byGroup = groupNumbers(groups.numbers, groups.groupAt, groups.groups.length);
    const numbers = [byGroup[1], byGroup[0]]; // the plain lines, the sevens
    const keys = t.log.keysAt(byTemplate, [uint(1), 0], "x");
    const plain = keys[0].bytes, seven = keys[1].bytes;
    immutable(ubyte)[] none = plain ~ cast(immutable(ubyte)[]) "not there";
    const found = t.log.placesOfKeys(allOf(t.log), byTemplate, [plain, seven, none], size_t.max, "topMessages");
    assert(found.length == 3, "every key within no budget");
    assert(found[0].numbers.array == numbers[0].array && found[0].places.filled == "line #", "the plain lines first");
    import std.format : format;
    import log_algebra.utils.place_values : PlaceSummary;

    assert(found[0].places.varying == format!"#1: >%s values, 1..%s"(PlaceSummary.kept, n - 1)
        && found[0].places.records == numbers[0].length);
    assert(found[1].numbers.array == numbers[1].array && found[1].places.filled == "line # seven");
    assert(found[1].places.places[0].least == 0 && found[1].places.places[0].most == (n - 1) / 7 * 7);
    assert(found[2].numbers.length == 0 && found[2].places.empty, "a key no record has");
    LogReading shorter = t.log.reading;
    shorter.snapshot = 10;
    const few = ComputedRecords(shorter, RecordNumbers.of([2, 3, 7, 9, 12])); // 12 past the snapshot of the set
    const ofFew = t.log.placesOfKeys(few, byTemplate, [plain], size_t.max, "x");
    assert(ofFew[0].numbers.array == [2, 3, 9] && ofFew[0].places.filled == "line {2|3|9}", "of the set alone");
    assert(t.log.placesOfKeys(allOf(t.log), byTemplate, null, size_t.max, "x").length == 0);
}

@("LeasedLog.placesOfKeys: the first keys within the budget, the first one whatever it keeps")
unittest
{
    auto t = TestLog(storeOf(3 * scanBlockLength));
    const byTemplate = groupingOf(t.log, Grouping.byTemplate());
    const keys = t.log.keysAt(byTemplate, [uint(1), 0], "x");
    const plain = keys[0].bytes, seven = keys[1].bytes;
    const both = t.log.placesOfKeys(allOf(t.log), byTemplate, [seven, plain], size_t.max, "x");
    const sevenBytes = both[0].numbers.length * uint.sizeof + both[0].places.memoryBytes;
    const first = t.log.placesOfKeys(allOf(t.log), byTemplate, [seven, plain], sevenBytes + 1, "x");
    assert(first.length == 1 && first[0].numbers.array == both[0].numbers.array, "the plain lines past the budget");
    assert(first[0].places.filled == both[0].places.filled && first[0].places.records == both[0].places.records);
    // room for both and what the pass builds besides them, a few hundred bytes
    const plainBytes = both[1].numbers.length * uint.sizeof + both[1].places.memoryBytes;
    const two = t.log.placesOfKeys(allOf(t.log), byTemplate, [seven, plain], 2 * (sevenBytes + plainBytes), "x");
    assert(two.length == 2 && two[0].numbers.array == both[0].numbers.array
        && two[1].numbers.array == both[1].numbers.array, "within the budget: both");
    const one = t.log.placesOfKeys(allOf(t.log), byTemplate, [plain, seven], 1, "x");
    assert(one.length == 1 && one[0].numbers.length == 3 * scanBlockLength - both[0].numbers.length,
        "the first key whole, past the budget alone");
}

@("LeasedLog.placesOfKeys: another generation, cancelled as for a scan")
unittest
{
    auto t = TestLog(storeOf(30));
    const byTemplate = groupingOf(t.log, Grouping.byTemplate());
    const key = t.log.keysAt(byTemplate, [uint(0)], "x")[0].bytes;
    LogReading anew = t.log.reading;
    ++anew.log.generation;
    assert(errorOf(t.log.placesOfKeys(ComputedRecords.allBelow(anew, 5), byTemplate, [key], size_t.max, "x"))
        == CoreErrorKind.logClosed);
    t.cancel.on = true;
    assert(errorOf(t.log.placesOfKeys(allOf(t.log), byTemplate, [key], size_t.max, "x")) == CoreErrorKind.cancelled);
}

@("LeasedLog.group: a set written out, below its snapshot; another generation, cancelled as for a scan")
unittest
{
    auto t = TestLog(storeOf(30));
    const byTemplate = groupingOf(t.log, Grouping.byTemplate());
    LogReading shorter = t.log.reading;
    shorter.snapshot = 10;
    const set = ComputedRecords(shorter, RecordNumbers.of([2, 7, 9]));
    const groups = t.log.group(set, byTemplate, GroupKeep.records, "groupBy");
    assert(groups.reading.snapshot == 10 && groups.groups.length == 2 && groups.groups[0].first == 2);
    assert(groups.numbers.array == [2, 7, 9] && groups.groupAt == [0, 1, 0], "a position a record of the set");
    LogReading anew = t.log.reading;
    ++anew.log.generation;
    assert(errorOf(t.log.group(ComputedRecords.allBelow(anew, 30), byTemplate, GroupKeep.records, "x"))
        == CoreErrorKind.logClosed);
    t.cancel.on = true;
    assert(errorOf(t.log.group(allOf(t.log), byTemplate, GroupKeep.records, "x")) == CoreErrorKind.cancelled);
}

@("LeasedLog.group: the cells of the groups chosen alone, the choice made of the groups whole, once")
unittest
{
    auto t = TestLog(storeOf(3 * scanBlockLength));
    size_t calls;
    const groups = t.log.group(allOf(t.log), groupingOf(t.log, Grouping.byTemplate()), GroupKeep.counts, "topMessages",
        (const(RecordGroup)[] all) {
            ++calls;
            assert(all.length == 2 && all[0].count + all[1].count == 3 * scanBlockLength, "after the whole fold");
            assert(all[0].cells.length == 0 && all[1].cells.length == 0, "no cells made yet");
            return [uint(1)];
        });
    assert(calls == 1 && groups.groups.length == 2);
    assert(groups.groups[0].cells.length == 0 && textOf(groups.groups[1].cells[0]) == "line #", "the chosen one only");
    assert(groups.groups[0].keyBytes > groups.groups[1].keyBytes && groups.groups[1].keyBytes > 0,
        "the bytes of every key, of cells or not");
}

@("LeasedLog.timeCounts: the records of a set a step of time from an origin, in order; those without a time apart")
unittest
{
    auto t = TestLog(canStore([20, 1, 12, noTime, 25, 2, 15]));
    const counts = t.log.timeCounts(allOf(t.log), 10 * second, 0, "histogram");
    assert(counts.reading == withoutClock(t.log.reading) && counts.untimed == 1);
    assert(counts.steps == [StepCount(0, 2), StepCount(1, 2), StepCount(2, 2)],
        "in order, whatever the order of the log");
    const fromFive = t.log.timeCounts(allOf(t.log), 10 * second, 5 * second, "histogram");
    assert(fromFive.steps == [StepCount(-1, 2), StepCount(0, 1), StepCount(1, 2), StepCount(2, 1)],
        "1 s and 2 s before the origin: a step below 0");
    LogReading shorter = t.log.reading;
    shorter.snapshot = 4;
    const some = t.log.timeCounts(ComputedRecords(shorter, RecordNumbers.of([1, 3, 5])), 10 * second, 0, "histogram");
    assert(some.steps == [StepCount(0, 1)] && some.untimed == 1 && some.reading.snapshot == 4, "below its snapshot");
}

@("LeasedLog.timeCounts: a log without a time column a wrong argument; cancelled as for a scan")
unittest
{
    auto plain = TestLog(storeOf(5));
    assert(errorOf(plain.log.timeCounts(allOf(plain.log), second, 0, "histogram")) == CoreErrorKind.badArgument);
    auto t = TestLog(canStore([1, 2, 3]));
    import core.exception : AssertError;
    import std.exception : assertThrown;

    LogSource source = t.log;
    // An empty set: no time is put in a step, only the contract of the method can stop it
    assertThrown!AssertError(source.timeCounts(ComputedRecords(t.log.reading), 0, 0, "histogram"),
        "a step of 0: a fault of the engine");
    t.cancel.on = true;
    assert(errorOf(t.log.timeCounts(allOf(t.log), second, 0, "histogram")) == CoreErrorKind.cancelled);
}

@("LeasedLog.rowsOf: a row of cells a record of a set, made from it decoded, in the order of their numbers")
unittest
{
    import log_algebra.cells : columnCells;
    import log_core.log_message : LogMessage;
    import std.sumtype : match;

    auto t = TestLog(storeOf(3 * scanBlockLength)); // several blocks, made at once, given in order
    const columns = t.log.columns;
    immutable(Cell)[] rowOf(ref const(LogMessage!wchar) msg)
    {
        return columnCells(msg, columns, LogClock.init);
    }

    const rows = t.log.rowsOf(allOf(t.log), &rowOf, "materialize");
    assert(rows.length == 3 * scanBlockLength);
    foreach (i, ref row; rows)
        assert(row.record == i);
    assert(rows[7].cells[$ - 1].match!((string s) => s == "line 7 seven", _ => false));
    LogReading shorter = t.log.reading;
    shorter.snapshot = 10;
    const some = t.log.rowsOf(ComputedRecords(shorter, RecordNumbers.of([3, 9, 12])), &rowOf, "materialize");
    assert(some.length == 2 && some[0].record == 3 && some[1].record == 9, "below the snapshot of the set");
    LogReading anew = t.log.reading;
    ++anew.log.generation;
    assert(errorOf(t.log.rowsOf(ComputedRecords.allBelow(anew, 5), &rowOf, "x")) == CoreErrorKind.logClosed);
    t.cancel.on = true;
    assert(errorOf(t.log.rowsOf(allOf(t.log), &rowOf, "x")) == CoreErrorKind.cancelled);
}

@("LeasedLog.inTimes: a log without a time column is a wrong argument; closed and cancelled as for a scan")
unittest
{
    import std.exception : collectException;

    auto plain = TestLog(storeOf(5));
    auto e = collectException!CoreException(plain.log.inTimes(allOf(plain.log), seconds(1, 2), "range"));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "range");
    long time;
    assert(collectException!CoreException(plain.log.edgeTime(allOf(plain.log), Direction.forward, time, "x")) !is null);

    auto cancelled = TestLog(canStore([1, 9, 3, 4]));
    cancelled.cancel.on = true;
    assert(errorOf(cancelled.log.inTimes(allOf(cancelled.log), seconds(4, 6), "range")) == CoreErrorKind.cancelled);
    auto closed = TestLog(canStore([1, 9, 3, 4]));
    const base = allOf(closed.log);
    closed.log.close();
    assert(errorOf(closed.log.inTimes(base, seconds(4, 6), "range")) == CoreErrorKind.logClosed);
}

@("LeasedLog.mark: the records of a base some filter matches, with the mask of the filters, keys and time")
unittest
{
    import log_algebra.key : compile, Key;
    import log_algebra.log_source : MarkedRecord;
    import utils.portable_regex : PortableRegex;

    auto t = TestLog(canStore([1, 2, noTime, 4]));
    // candump lines: "(1.000000) can0 123#00", the data "00" their text
    const all = SearchFilter.fromChips([SearchChip("00")]);
    const none_ = SearchFilter.fromChips([SearchChip("zzz")]);
    const key = compile(Key.byExtract(PortableRegex.parse(`can(\d)`), PortableRegex.parse(`can(\d)`), 1, "channel"),
        t.log.columns, t.log.reading.clock, "blocks");
    KeyTable!() keys;
    const marked = t.log.mark(allOf(t.log), [none_, all], key, keys, "blocks");
    assert(marked.reading == withoutClock(t.log.reading));
    assert(marked.rows.length == 3, "the record of no time is no candump line: its text has no 00");
    with (marked.rows[0])
        assert(record == 0 && matched == 0b10 && openKeyed && closeKeyed && openKey == closeKey && timed
            && ns == 1 * second);
    assert(marked.rows[2].record == 3 && marked.rows[2].ns == 4 * second);
    assert(t.log.mark(allOf(t.log), [none_], key, keys, "blocks").rows.length == 0);
}

@("LeasedLog.mark: marks of one table of keys share the number of a key, over blocks, as an opening and a closing")
unittest
{
    import log_algebra.key : compile, Key;
    import log_algebra.log_source : MarkedRecord;
    import utils.portable_regex : PortableRegex;

    // Keys by tens of thousands, over the blocks of the fold: the openings every line, the closings the sevens
    const n = 3 * scanBlockLength;
    auto t = TestLog(storeOf(n));
    const key = compile(Key.byExtract(PortableRegex.parse(`line (\d+)\d{4}`),
        PortableRegex.parse(`line (\d+)\d{4} seven`), 1), t.log.columns, t.log.reading.clock, "blocks");
    KeyTable!() keys;
    const opening = t.log.mark(allOf(t.log), [SearchFilter.fromChips([SearchChip("line")])], key, keys, "blocks");
    const closing = t.log.mark(allOf(t.log), [sevens], key, keys, "blocks");
    assert(keys.length == 4, "the keys 1 to 4 of both marks");
    assert(opening.rows.length == n && !opening.rows[9_999].openKeyed && opening.rows[10_000].openKeyed);
    foreach (ref row; opening.rows[10_000 .. $])
        assert(row.openKey == row.record / 10_000 - 1, "numbered by first records, one over the blocks");
    foreach (ref row; closing.rows)
        if (row.record >= 10_000)
            assert(row.closeKeyed && row.closeKey == opening.rows[row.record].openKey, "one number in both marks");
}

@("LeasedLog.keyedTimesOf: each record of a set with a time and an opening key, with them")
unittest
{
    import log_algebra.key : compile, Key;
    import utils.portable_regex : PortableRegex;

    auto t = TestLog(canStore([1, 2, noTime, 4]));
    const clock = t.log.reading.clock;
    const none = t.log.keyedTimesOf(allOf(t.log), compile(Key.none, t.log.columns, clock, "gapRuns"), "gapRuns");
    assert(none.length == 3 && none[2] == KeyedTime(3, 4 * second, 0), "the record of no time left out");
    const byChannel = t.log.keyedTimesOf(allOf(t.log),
        compile(Key.byColumns(["channel"]), t.log.columns, clock, "gapRuns"), "gapRuns");
    assert(byChannel.length == 3 && byChannel[0].key == byChannel[1].key);
}

@("LeasedLog.keyedTimesOf: the number of a key one over the blocks of the fold, keys numbered by first records")
unittest
{
    import domain.index.test_store : canStore;
    import log_algebra.key : compile, Key;
    import std.format : format;

    // A channel by tens of thousands of records: can0 to can4 over three blocks of the fold
    const n = 3 * scanBlockLength;
    string lines;
    foreach (i; 0 .. n)
        lines ~= format!"(%d.000000) can%d 123#00\n"(i + 1, i / 10_000); // from 1 s: a time of 0 is none (timeSet)
    auto t = TestLog(canStore(new TestSource(lines), scanBlockLength));
    const keyed = t.log.keyedTimesOf(allOf(t.log),
        compile(Key.byColumns(["channel"]), t.log.columns, t.log.reading.clock, "gapRuns"), "gapRuns");
    assert(keyed.length == n);
    foreach (one; keyed)
        assert(one.key == one.record / 10_000 && one.ns == (one.record + 1) * second);
}

@("LeasedLog.keyedTimesOf: the time of a record decoded is the one timesOf reads, of the kind of the time column only")
unittest
{
    import domain.index.test_store : storeOf;
    import formats.syslog.syslog : SyslogFormat;
    import log_algebra.key : compile, Key;

    auto t = TestLog(storeOf(new TestSource("2026-11-03T14:22:01.123456+01:00 host app[1]: a zone
"
        ~ "2026-11-03T14:22:01 host app: no zone
no time
2026-11-03T14:22:05+01:00 host app[1]: b
"),
        new SyslogFormat(SyslogFormat.Kind.Iso, false)));
    const base = allOf(t.log);
    long[uint] times;
    foreach (timed; t.log.timesOf(base, "x"))
        times[timed.record] = timed.ns;
    const keyed = t.log.keyedTimesOf(base, compile(Key.none, t.log.columns, t.log.reading.clock, "x"), "x");
    assert(keyed.length == times.length);
    foreach (one; keyed)
        assert(one.record in times && one.ns == times[one.record]);
    assert(keyed.length == 2 && keyed[0].record == 0 && keyed[1].record == 3,
        "a time of another kind, or none, is no time of the column: the records with a zone alone");
}

@("LeasedLog.mark: the reading the shorter of the base's and the log's; more than 32 filters a fault; stopped as a scan")
unittest
{
    import log_algebra.key : compile, Key;

    auto source = new TestSource(numberedLines(0, 20));
    auto store = storeOf(source);
    auto early = TestLog(store);
    const base = allOf(early.log);
    source.write(numberedLines(20, 50));
    scanRest(store);
    auto t = TestLog(store);
    const none = compile(Key.none, t.log.columns, t.log.reading.clock, "blocks");
    KeyTable!() keys;
    const marked = t.log.mark(base, [sevens], none, keys, "blocks");
    assert(marked.reading.snapshot == 20 && marked.rows.length == 3);
    assert(keys.length == 0, "no key: no table of keys asked");
    foreach (ref row; marked.rows)
        assert(row.openKeyed && row.closeKeyed && row.openKey == 0 && row.closeKey == 0, "one key, 0, for all");
    LogFilter!wchar[] many;
    foreach (_; 0 .. 33)
        many ~= cast(LogFilter!wchar) sevens;
    auto e = collectException!CoreException(t.log.mark(base, many, none, keys, "blocks"));
    assert(e !is null && e.error.kind == CoreErrorKind.internal);
    t.cancel.on = true;
    assert(collectException!CoreException(t.log.mark(base, [sevens], none, keys, "blocks")).error.kind
        == CoreErrorKind.cancelled);
}

@("LeasedLog.scanTree: the records of a base a filter matches, forward and backward, with or without a limit")
unittest
{
    auto t = TestLog(storeOf(100));
    const all = allOf(t.log);
    const found = t.log.scanTree(sevensOf(all), null, noLimit, Direction.forward, "scan");
    assert(found.numbers.array == multiplesOf7(0, 100));
    assert(found.reading == LogReading(testLog, 100));
    assert(t.log.scanTree(sevensOf(all), null, 3, Direction.forward, "scan").numbers.array == [0, 7, 14]);
    assert(t.log.scanTree(sevensOf(all), null, 2, Direction.backward, "scan").numbers.array == [91, 98], "the last ones, in order");
    assert(t.log.scanTree(sevensOf(all), null, noLimit, Direction.backward, "scan").numbers.array == multiplesOf7(0, 100));
    assert(t.log.scanTree(sevensOf(all), null, 0, Direction.forward, "scan").numbers.empty);
}

@("LeasedLog.scanTree: a base of runs or of a set scans only its records")
unittest
{
    auto t = TestLog(storeOf(100));
    const reading = t.log.reading;
    const runs = runsOf(reading, 10, 30, 50, 56);
    assert(t.log.scanTree(sevensOf(runs), null, noLimit, Direction.forward, "scan").numbers.array == [14, 21, 28, 56]);
    const set = ComputedRecords(reading, RecordNumbers.of([1, 7, 8, 14, 15]));
    assert(t.log.scanTree(sevensOf(set), null, noLimit, Direction.forward, "scan").numbers.array == [7, 14]);
    import log_algebra.caveats : Caveated;
    import log_algebra.operations : after, before;

    const cut = before(after(Caveated!ComputedRecords(allOf(t.log)), 20), 50).value;
    assert(t.log.scanTree(sevensOf(cut), null, noLimit, Direction.forward, "scan").numbers.array == [21, 28, 35, 42, 49]);
}

@("LeasedLog.scanTree: a base found when the log was shorter: the result of that length, every number below it")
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
    const found = later.log.scanTree(sevensOf(base), null, noLimit, Direction.forward, "scan");
    assert(found.numbers.array == [0, 7, 14] && found.reading.snapshot == 20);
    assert(later.log.scanTree(sevensOf(allOf(later.log)), null, noLimit, Direction.forward, "scan").numbers.array == multiplesOf7(0, 50));
}

@("LeasedLog.scanTree: a limit stops the scan of a computed set early too")
unittest
{
    auto t = TestLog(storeOf(moreThanInFlight));
    const found = t.log.scanTree(sevensOf(allOf(t.log)), null, 3, Direction.forward, "scan");
    assert(found.numbers.array == [0, 7, 14]);
    assert(t.progress.positions < moreThanInFlight, "not every record scanned");
}

@("LeasedLog.scanTree: a base of another log is a wrong argument, of another generation a log closed")
unittest
{
    auto t = TestLog(storeOf(20));
    const other = runsOf(LogReading(LogRef(DocumentId(2), 3), 20), 0, 19);
    assert(errorOf(t.log.scanTree(sevensOf(other), null, noLimit, Direction.forward, "scan")) == CoreErrorKind.badArgument);
    const older = runsOf(LogReading(LogRef(DocumentId(1), 2), 20), 0, 19);
    assert(errorOf(t.log.scanTree(sevensOf(older), null, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);
}

@("LeasedLog.scanTree: a log closing or lost is closed; a cancel is a cancel")
unittest
{
    auto closing = storeOf(20);
    auto t = TestLog(closing);
    closing.markClosing();
    assert(errorOf(t.log.scanTree(sevensOf(allOf(t.log)), null, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);

    auto source = new TestSource(numberedLines(0, 20));
    auto lost = TestLog(storeOf(source));
    source.lose();
    assert(errorOf(lost.log.scanTree(sevensOf(allOf(lost.log)), null, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);

    auto cancelled = TestLog(storeOf(20));
    cancelled.cancel.on = true;
    assert(errorOf(cancelled.log.scanTree(sevensOf(allOf(cancelled.log)), null, noLimit, Direction.forward, "scan"))
        == CoreErrorKind.cancelled);
}

@("LeasedLog.scanTree: its errors name the operation of the script that scans")
unittest
{
    import std.exception : collectException;

    auto source = new TestSource(numberedLines(0, 20));
    auto t = TestLog(storeOf(source));
    const base = allOf(t.log);
    source.lose();
    auto e = collectException!CoreException(t.log.scanTree(sevensOf(base), null, noLimit, Direction.forward, "first"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "first", e.error.where);
    const older = runsOf(LogReading(LogRef(DocumentId(1), 2), 20), 0, 19);
    e = collectException!CoreException(t.log.scanTree(sevensOf(older), null, noLimit, Direction.forward, "last"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "last", e.error.where);
    auto cancelled = TestLog(storeOf(20));
    cancelled.cancel.on = true;
    e = collectException!CoreException(cancelled.log.scanTree(sevensOf(allOf(cancelled.log)), null, noLimit, Direction.forward,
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
    assert(errorOf(t.log.scanTree(sevensOf(base), null, noLimit, Direction.forward, "scan")) == CoreErrorKind.logClosed);
    auto e = collectException!CoreException(t.log.columns);
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
    e = collectException!CoreException(t.log.reading);
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
}

@("LeasedLog.scanTree: an empty base finds nothing")
unittest
{
    auto t = TestLog(storeOf(20));
    assert(t.log.scanTree(sevensOf(ComputedRecords(t.log.reading, RecordNumbers.init)), null, noLimit,
        Direction.forward, "scan")
        .numbers.empty);
    auto empty = TestLog(storeOf(0));
    assert(empty.log.scanTree(sevensOf(allOf(empty.log)), null, noLimit, Direction.backward, "scan").numbers.empty);
}

@("LeasedLog.scanTree: the records of a tree, as the scans of its steps find them; a limit, a direction")
unittest
{
    import log_algebra.predicate : Predicate;
    import log_algebra.record_node : RecordNode;
    import utils.portable_regex : PortableRegex;

    auto t = TestLog(storeOf(100));
    const reading = t.log.reading;
    const seven = Predicate.matching(null, PortableRegex.parse("seven", ""));
    const found = RecordNode.where(RecordNode.all(reading.log), seven);
    const all = t.log.scanTree(found, null, noLimit, Direction.forward, "where");
    assert(all.numbers.array == multiplesOf7(0, 100) && all.reading == LogReading(testLog, 100));
    assert(t.log.scanTree(found, null, 3, Direction.forward, "first").numbers.array == [0, 7, 14]);
    assert(t.log.scanTree(found, null, 2, Direction.backward, "last").numbers.array == [91, 98]);
    assert(t.log.scanTree(found, null, 0, Direction.forward, "first").numbers.empty);
    const set = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1, 7, 8, 14, 15])));
    assert(t.log.scanTree(RecordNode.intersect(set, found), null, noLimit, Direction.forward, "where").numbers.array
        == [7, 14], "a set leads");
    uint[] rest = multiplesOf7(0, 100);
    rest = rest[0 .. 1] ~ rest[3 .. $]; // but 7 and 14
    assert(t.log.scanTree(RecordNode.subtract(found, set), null, noLimit, Direction.forward, "where").numbers.array
        == rest, "the set taken away");
}

@("LeasedLog.scanTree, countTree: a tree built on a shorter log is run on all of it, unless a frozen set cuts it")
unittest
{
    import domain.index.test_store : scanRest;
    import log_algebra.predicate : Predicate;
    import log_algebra.record_node : RecordNode;
    import utils.portable_regex : PortableRegex;

    auto source = new TestSource(numberedLines(0, 20));
    auto store = storeOf(source);
    auto early = TestLog(store);
    const seven = Predicate.matching(null, PortableRegex.parse("seven", ""));
    const tree = RecordNode.where(RecordNode.all(testLog), seven); // built when it had 20
    source.write(numberedLines(20, 50));
    scanRest(store);
    auto later = TestLog(store);
    const found = later.log.scanTree(tree, null, noLimit, Direction.forward, "where");
    assert(found.numbers.array == multiplesOf7(0, 50) && found.reading.snapshot == 50, "what was written since too");
    const counted = later.log.countTree(tree, null, "count");
    assert(counted.count == found.numbers.length && counted.reading == found.reading);
    const frozen = RecordNode.intersect(tree, RecordNode.of(ComputedRecords(LogReading(testLog, 20),
            RecordNumbers.of([7, 14]))));
    assert(later.log.countTree(frozen, null, "count").reading.snapshot == 20, "a frozen set: read no further");
}

@("LeasedLog.scanTree: a limit stops the scan early, and is no cancel")
unittest
{
    import log_algebra.predicate : Predicate;
    import log_algebra.record_node : RecordNode;
    import utils.portable_regex : PortableRegex;

    auto t = TestLog(storeOf(moreThanInFlight));
    const seven = Predicate.matching(null, PortableRegex.parse("seven", ""));
    const tree = RecordNode.where(RecordNode.all(testLog), seven);
    assert(t.log.scanTree(tree, null, 3, Direction.forward, "first").numbers.array == [0, 7, 14]);
    assert(t.progress.positions < moreThanInFlight, "not every record scanned");
}

@("LeasedLog.scanTree, countTree: its errors: another log, a column it hasn't, log closed, lost, cancelled")
unittest
{
    import log_algebra.predicate : Predicate;
    import log_algebra.record_node : RecordNode;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import utils.portable_regex : PortableRegex;

    const seven = Predicate.matching(null, PortableRegex.parse("seven", ""));
    auto t = TestLog(storeOf(20));
    foreach (reading; [LogReading(LogRef(DocumentId(2), 3), 20), LogReading(LogRef(DocumentId(1), 2), 20)])
    {
        const kind = reading.log.log == DocumentId(2) ? CoreErrorKind.badArgument : CoreErrorKind.logClosed;
        const tree = RecordNode.where(RecordNode.all(reading.log), seven);
        assert(errorOf(t.log.scanTree(tree, null, noLimit, Direction.forward, "where")) == kind);
        assert(errorOf(t.log.countTree(tree, null, "count")) == kind);
    }
    const nonsense = RecordNode.where(RecordNode.all(t.log.reading.log),
        Predicate.condition("no such column", Check.Contains, ModelValue("x")));
    assert(errorOf(t.log.scanTree(nonsense, null, noLimit, Direction.forward, "where")) == CoreErrorKind.badArgument);

    auto closing = storeOf(20);
    auto c = TestLog(closing);
    const tree = RecordNode.where(RecordNode.all(c.log.reading.log), seven);
    closing.markClosing();
    assert(errorOf(c.log.scanTree(tree, null, noLimit, Direction.forward, "where")) == CoreErrorKind.logClosed);
    assert(errorOf(c.log.countTree(tree, null, "count")) == CoreErrorKind.logClosed);

    auto source = new TestSource(numberedLines(0, 20));
    auto lost = TestLog(storeOf(source));
    const lostTree = RecordNode.where(RecordNode.all(lost.log.reading.log), seven);
    source.lose();
    assert(errorOf(lost.log.scanTree(lostTree, null, noLimit, Direction.forward, "where")) == CoreErrorKind.logClosed);

    auto stopped = TestLog(storeOf(20));
    const stoppedTree = RecordNode.where(RecordNode.all(stopped.log.reading.log), seven);
    stopped.cancel.on = true;
    assert(errorOf(stopped.log.scanTree(stoppedTree, null, noLimit, Direction.forward, "where")) == CoreErrorKind.cancelled);
    assert(errorOf(stopped.log.countTree(stoppedTree, null, "count")) == CoreErrorKind.cancelled);

    auto done = TestLog(storeOf(20));
    const doneTree = RecordNode.where(RecordNode.all(done.log.reading.log), seven);
    done.log.close();
    assert(errorOf(done.log.scanTree(doneTree, null, noLimit, Direction.forward, "where")) == CoreErrorKind.logClosed);
    assert(errorOf(done.log.countTree(doneTree, null, "count")) == CoreErrorKind.logClosed);
}

@("LeasedLog.scanTree, countTree: a slice by position inside a tree: its records are run first, to the position it ends at")
unittest
{
    import log_algebra.predicate : Predicate;
    import log_algebra.record_node : RecordNode;
    import utils.portable_regex : PortableRegex;

    auto t = TestLog(storeOf(moreThanInFlight));
    const reading = t.log.reading;
    const seven = Predicate.matching(null, PortableRegex.parse("seven", ""));
    const sevens_ = RecordNode.where(RecordNode.all(reading.log), seven);
    const all = multiplesOf7(0, moreThanInFlight);
    const middle = RecordNode.sliceByCount(sevens_, 2, 3);
    assert(t.log.scanTree(middle, null, noLimit, Direction.forward, "slice").numbers.array == all[2 .. 5]);
    assert(t.progress.positions < moreThanInFlight, "the scan stopped at the fifth: no more is needed");
    assert(t.log.countTree(middle, null, "count").count == 3);
    assert(t.log.scanTree(middle, null, 2, Direction.backward, "last").numbers.array == all[3 .. 5], "a limit on a slice");
    const sliced = (size_t offset, size_t count) => t.log.scanTree(RecordNode.sliceByCount(sevens_, offset, count),
        null, noLimit, Direction.forward, "slice").numbers;
    assert(sliced(0, 4).array == all[0 .. 4]);
    assert(sliced(all.length - 1, 99).array == all[$ - 1 .. $], "fewer at its end");
    assert(sliced(all.length, 5).empty);
    assert(sliced(1, 0).empty);
    const nested = RecordNode.sliceByCount(RecordNode.sliceByCount(sevens_, 1, 10), 2, 3);
    assert(t.log.scanTree(nested, null, noLimit, Direction.forward, "slice").numbers.array == all[3 .. 6]);
    const joined = RecordNode.intersect(RecordNode.unite(RecordNode.sliceByCount(sevens_, 0, 2),
            RecordNode.sliceByCount(sevens_, 4, 2)), RecordNode.where(RecordNode.all(reading.log),
            Predicate.matching(null, PortableRegex.parse("line 7", ""))));
    assert(t.log.scanTree(joined, null, noLimit, Direction.forward, "where").numbers.array == [7], "slices among others");
    const behind = RecordNode.subtract(sevens_, RecordNode.sliceByCount(sevens_, 0, 3));
    assert(t.log.scanTree(behind, null, 2, Direction.forward, "first").numbers.array == all[3 .. 5], "a slice subtracted");
}

version (unittest)
{
    // Candump records 0 to 7, the second n of each, over a ring; a set of its records made while it
    // had them all is `old`; then its first three went
    private struct TrimmedLog
    {
        RecordStore store;
        ComputedRecords old;

        static TrimmedLog of()
        {
            import domain.index.test_store : canLines, ringStore;
            import formats.can.candump : CandumpFormat;

            TrimmedLog t;
            t.store = ringStore(canLines([0, 1, 2, 3, 4, 5, 6, 7]), new CandumpFormat());
            t.old = runsOf(LogReading(testLog, 8, LogClock.init.of(TimeKind.Absolute)), 0, 4, 6, 7);
            t.store.trim(t.store.records.offsetOf(3));
            assert(t.store.first == 3);
            return t;
        }
    }
}

@("LeasedLog.reading: the first record left of a log whose head went")
unittest
{
    auto t = TestLog(TrimmedLog.of().store);
    assert(t.log.reading.first == 3 && t.log.reading.snapshot == 8);
    assert(TestLog(storeOf(5)).log.reading.first == 0);
}

@("LeasedLog: a set made before the head of the log went is read from the first record left, by every read")
unittest
{
    import log_algebra.grouping : compileGrouping = compile, Grouping;
    import log_algebra.key : compileKey = compile, Key;
    import std.algorithm.iteration : map;
    import std.algorithm.comparison : equal;

    auto trimmed = TrimmedLog.of();
    auto t = TestLog(trimmed.store);
    auto log = t.log;
    const old = trimmed.old;
    static immutable left = [3, 4, 6, 7];

    const every = SearchFilter.fromChips([SearchChip("00")]);
    const found = log.scanTree(matchingEvery(old), null, noLimit, Direction.forward, "x");
    assert(found.numbers.array == left && found.reading.first == 3);
    assert(log.scanTree(matchingEvery(old), null, 2, Direction.forward, "x").numbers.array == [3, 4]);
    assert(log.scanTree(matchingEvery(old), null, 3, Direction.backward, "x").numbers.array == [4, 6, 7]);
    assert(log.inTimes(old, seconds(0, 6), "x").numbers.array == [3, 4, 6]);
    assert(log.timesOf(old, "x").map!(r => r.record).equal(left));
    const key = compileKey(Key.none, log.columns, log.reading.clock, "x");
    KeyTable!() keys;
    assert(log.mark(old, [every], key, keys, "x").rows.map!(r => r.record).equal(left));
    assert(log.keyedTimesOf(old, key, "x").map!(r => r.record).equal(left));
    const groups = log.group(old, compileGrouping(Grouping.byTemplate(null), log.columns, log.reading.clock, "x"),
        GroupKeep.records, "x");
    assert(groups.groups.length == 1 && groups.groups[0].count == 4 && groups.groups[0].first == 3);
    size_t counted;
    foreach (step; log.timeCounts(old, second, 0, "x").steps)
        counted += step.count;
    assert(counted == 4);
    immutable(Cell)[] noCells(ref const(LogMessage!wchar) msg)
    {
        return null;
    }

    assert(log.rowsOf(old, &noCells, "x").map!(r => r.record).equal(left));
    long ns;
    assert(log.edgeTime(old, Direction.forward, ns, "x") && ns == 3 * second);
    const gone = runsOf(old.reading, 0, 2);
    assert(!log.edgeTime(gone, Direction.forward, ns, "x"), "each of its records went");
    assert(log.scanTree(matchingEvery(gone), null, noLimit, Direction.forward, "x").numbers.empty);
}

@("LeasedLog: a read stopped for the room of its records says so, not that the log is closed")
unittest
{
    import domain.index.test_store : ringStore;

    auto store = ringStore(numberedLines(0, 20));
    auto t = TestLog(store);
    const every = allOf(t.log);
    store.askRoom(store.records.offsetOf(5));
    assert(errorOf(t.log.scanTree(sevensOf(every), null, noLimit, Direction.forward, "x")) == CoreErrorKind.roomNeeded);
    auto later = TestLog(store);
    assert(later.log.reading.first == 5, "evaluated again: past it");
}

@("LeasedLog: a pass tells its growth after each block: the groups so far, its bytes never less")
unittest
{
    import log_algebra.cells : columnCells;
    import log_algebra.key : compile, Key;
    import log_core.log_message : LogMessage;

    auto t = TestLog(storeOf(3 * scanBlockLength)); // 3 blocks: 3 reports
    const groups = t.log.group(allOf(t.log), groupingOf(t.log, Grouping.byTemplate()), GroupKeep.records, "groupBy");
    // Before the fold, after each of the 3 blocks, after the fold
    assert(t.growth.told("groupBy", 5) && t.growth.reports[$ - 1].groups == groups.groups.length);
    assert(t.growth.reports[0].groups == 0 && t.growth.reports[0].bytes == 3 * scanBlockLength * uint.sizeof,
        "before the fold: the group of each record it is about to keep");
    assert(t.growth.reports[0].ofRecords && !t.growth.reports[1].ofRecords && !t.growth.reports[$ - 1].ofRecords,
        "the report of the records of the set alone said so");
    assert(t.growth.reports[$ - 1].bytes >= t.growth.reports[$ - 2].bytes
        + groups.groups.length * (RecordGroup.sizeof + Cell.sizeof), "after the fold: the groups and their cells");
    t.growth.reports = null;
    t.log.group(allOf(t.log), groupingOf(t.log, Grouping.byTemplate()), GroupKeep.counts, "distinct");
    assert(t.growth.told("distinct", 4), "nothing a record taken: no report before the fold");
    t.growth.reports = null;
    const columns = t.log.columns;
    immutable(Cell)[] rowOf(ref const(LogMessage!wchar) msg)
    {
        return columnCells(msg, columns, LogClock.init);
    }

    const rows = t.log.rowsOf(allOf(t.log), &rowOf, "durations");
    assert(t.growth.told("durations", 3) && t.growth.reports[$ - 1].groups == 0);
    assert(t.growth.reports[$ - 1].bytes >= rows.length * (RecordRow.sizeof + columns.length * Cell.sizeof),
        "the rows and their cells");
    t.growth.reports = null;
    const key = compile(Key.none, t.log.columns, t.log.reading.clock, "blocks");
    KeyTable!() keys;
    t.log.mark(allOf(t.log), [sevens], key, keys, "blocks");
    assert(t.growth.told("blocks", 3));
}

@("LeasedLog: the passes of time and the histogram tell their growth; the histogram its steps as groups")
unittest
{
    import log_algebra.key : compile, Key;

    auto t = TestLog(canStore([1, 2, noTime, 4, 15, 25]));
    t.log.timesOf(allOf(t.log), "around");
    assert(t.growth.told("around", 1) && t.growth.reports[0].bytes >= 5 * TimedRecord.sizeof);
    t.growth.reports = null;
    t.log.keyedTimesOf(allOf(t.log), compile(Key.none, t.log.columns, t.log.reading.clock, "gapRuns"), "gapRuns");
    assert(t.growth.told("gapRuns", 1) && t.growth.reports[0].bytes >= 5 * KeyedTime.sizeof);
    t.growth.reports = null;
    t.log.timeCounts(allOf(t.log), 10 * second, 0, "histogram");
    assert(t.growth.told("histogram", 1) && t.growth.reports[0].groups == 3);
}

@("LeasedLog: a growth answered false stops the pass, a cancel as for a scan; the last block too")
unittest
{
    auto t = TestLog(storeOf(3 * scanBlockLength));
    t.growth.refused = 1;
    assert(errorOf(t.log.group(allOf(t.log), groupingOf(t.log, Grouping.byTemplate()), GroupKeep.records, "groupBy"))
        == CoreErrorKind.cancelled);
    assert(t.growth.reports.length == 2, "no block merged after it");
    t.growth.reports = null;
    t.growth.refused = 0;
    assert(errorOf(t.log.group(allOf(t.log), groupingOf(t.log, Grouping.byTemplate()), GroupKeep.records, "groupBy"))
        == CoreErrorKind.cancelled);
    assert(t.growth.reports.length == 1 && t.growth.reports[0].groups == 0, "refused before the fold: no block merged");
    t.growth.reports = null;
    t.growth.refused = 4;
    assert(errorOf(t.log.group(allOf(t.log), groupingOf(t.log, Grouping.byTemplate()), GroupKeep.records, "groupBy"))
        == CoreErrorKind.cancelled, "refused after the fold, before the cells");
    auto timed = TestLog(canStore([1, 2, 4]));
    timed.growth.refused = 0;
    assert(errorOf(timed.log.timesOf(allOf(timed.log), "around")) == CoreErrorKind.cancelled, "its only block");
}

@("LeasedLog: no one told of the growth, a pass as before")
unittest
{
    auto store = storeOf(3 * scanBlockLength);
    auto pool = new TaskPool(1);
    scope (exit)
        pool.finish(true);
    auto log = new LeasedLog(testLog, store.lease, ScanResources(pool));
    assert(log.group(allOf(log), groupingOf(log, Grouping.byTemplate()), GroupKeep.records, "groupBy").groups.length
        == 2);
}

@("LeasedLog: every pass runs in portions when it has turns, the same answers, no turn kept")
unittest
{
    import core.time : Duration;
    import log_algebra.cells : columnCells;
    import log_algebra.key : compile, Key;
    import log_core.log_message : LogMessage;
    import utils.test_scan_turns : CountedTurns;

    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    auto turns = new CountedTurns(pool, Duration.zero);

    size_t takesSince;
    // That `pass` took turns, and gave every one back
    void tookTurns(string what)
    {
        assert(turns.takes > takesSince && turns.takes == turns.gives && !turns.held, what);
        takesSince = turns.takes;
    }

    auto lines = TestLog(storeOf(3 * scanBlockLength), turns);
    assert(lines.log.scanTree(sevensOf(allOf(lines.log)), null, noLimit, Direction.forward, "scan").numbers.array
        == multiplesOf7(0, 3 * scanBlockLength), "a scan finds what it finds on a pool");
    tookTurns("scan");
    const groups = lines.log.group(allOf(lines.log), groupingOf(lines.log, Grouping.byTemplate()), GroupKeep.records,
        "groupBy");
    assert(groups.groups.length == 2 && groups.groups[0].count == (3 * scanBlockLength + 6) / 7);
    tookTurns("group");
    immutable(Cell)[] rowOf(ref const(LogMessage!wchar) msg) => columnCells(msg, lines.log.columns, LogClock.init);
    assert(lines.log.rowsOf(allOf(lines.log), &rowOf, "materialize").length == 3 * scanBlockLength);
    tookTurns("rowsOf");

    auto times = TestLog(canStore([20, 1, 12, noTime, 25, 2, 15]), turns);
    assert(times.log.timeCounts(allOf(times.log), 10 * second, 0, "histogram").steps
        == [StepCount(0, 2), StepCount(1, 2), StepCount(2, 2)]);
    tookTurns("timeCounts");
    const set = ComputedRecords(times.log.reading, RecordNumbers.of([0, 2, 3]));
    assert(times.log.timesOf(set, "around") == [TimedRecord(0, 20 * second), TimedRecord(2, 12 * second)]);
    tookTurns("timesOf");
    const keyed = times.log.keyedTimesOf(allOf(times.log),
        compile(Key.none, times.log.columns, times.log.reading.clock, "gapRuns"), "gapRuns");
    assert(keyed.length == 6);
    tookTurns("keyedTimesOf");
    KeyTable!() keys;
    const key = compile(Key.none, times.log.columns, times.log.reading.clock, "blocks");
    const marked = times.log.mark(allOf(times.log), [SearchFilter.fromChips([SearchChip("00")])], key, keys, "blocks");
    assert(marked.rows.length == 6);
    tookTurns("mark");
    assert(times.log.inTimes(allOf(times.log), seconds(1, 12), "range").numbers.array == [1, 2, 5]);
    tookTurns("inTimes");
}

@("LeasedLog: a rule over what its passes gave tells its room before it builds it and stops as a pass is stopped")
unittest
{
    import std.exception : collectException;

    auto t = TestLog(storeOf(20));
    t.log.willBuild("changes", 1000);
    t.log.stopIfCancelled("changes");
    assert(t.growth.told("changes", 1) && t.growth.reports[0].bytes == 1000 && t.growth.reports[0].groups == 0);
    t.growth.refused = 1;
    auto e = collectException!CoreException(t.log.willBuild("changes", 2000));
    assert(e !is null && e.error.kind == CoreErrorKind.cancelled && e.error.where == "changes", "refused: stopped");
    t.cancel.on = true;
    e = collectException!CoreException(t.log.stopIfCancelled("changes"));
    assert(e !is null && e.error.kind == CoreErrorKind.cancelled && e.error.where == "changes");
    t.log.close();
    e = collectException!CoreException(t.log.willBuild("changes", 1));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
}

@("LeasedLog: a pass over the records decodes their payload only if its key or a filter of it reads it")
unittest
{
    import domain.index.test_store : AppLines;
    import log_algebra.grouping : compileGrouping = compile, Grouping;
    import log_algebra.key : compile, Key;
    import log_algebra.predicate : compilePredicate = compile, Predicate;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import utils.portable_regex : PortableRegex;

    enum lines = 1000;
    auto format = new AppLines;
    auto t = TestLog(storeOf(format, lines));
    const all = allOf(t.log);
    const clock = t.log.reading.clock;
    const seven = PortableRegex.parse(`(seven)`);
    const byApp = compileGrouping(Grouping.byColumns(["app"]), t.log.columns, clock, "x");
    const bySeven = compileGrouping(Grouping.byExtract(seven, 1), t.log.columns, clock, "x");
    const appKey = compile(Key.byColumns(["app"]), t.log.columns, clock, "x");
    const sevenKey = compile(Key.byExtract(seven, seven, 1), t.log.columns, clock, "x");
    const ofApp = compilePredicate(Predicate.condition("app", Check.Equals, ModelValue("a1")), t.log.columns);
    const withSeven = compilePredicate(Predicate.matching(null, seven), t.log.columns);
    enum sevenLines = 143, appLines = 333; // of 1000: divisible by 7, of a1
    format.takePayloads();

    assert(t.log.group(all, byApp, GroupKeep.counts, "x").groups.length == 3 && format.takePayloads() == 0);
    assert(t.log.group(all, bySeven, GroupKeep.counts, "x").groups[0].count == sevenLines
        && format.takePayloads() == lines);

    assert(t.log.keysAt(byApp, [uint(1), 2], "x")[0].found && format.takePayloads() == 0);
    assert(t.log.keysAt(bySeven, [uint(0), 7], "x")[1].found && format.takePayloads() == 2);

    assert(t.log.keyedTimesOf(all, appKey, "x").length == lines && format.takePayloads() == 0);
    assert(t.log.keyedTimesOf(all, sevenKey, "x").length == sevenLines && format.takePayloads() == lines);

    KeyTable!() keys;
    assert(t.log.mark(all, [ofApp], appKey, keys, "x").rows.length == appLines && format.takePayloads() == 0);
    assert(t.log.mark(all, [ofApp, withSeven], appKey, keys, "x").rows.length > appLines
        && format.takePayloads() == lines, "one of the filters reads it");
    KeyTable!() sevenKeys;
    size_t keyed;
    foreach (ref row; t.log.mark(all, [ofApp], sevenKey, sevenKeys, "x").rows)
        keyed += row.openKeyed;
    assert(keyed > 0 && format.takePayloads() == lines, "the key reads it");
}
