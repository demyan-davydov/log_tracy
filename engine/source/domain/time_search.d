//! The search of the records of a log by their time in a time column: whether the times go
//! in order, the first record at or past a time, the records that may lie in a span. Over the
//! time summary of the records (domain/index/time_summary) when it is of the column, the
//! records read by their time alone (Records.timeOf); over a sample and the decoded records
//! otherwise. Of a stream whose head went (Records.first) only the records left are read and
//! found; it has no summary. What reads records by time (the record
//! sets) calls it. And the time range of a log and whether its times go in order (timeFactsOf:
//! its least and its most time, by the summary), which File Info shows; the blocks of the summary of a column however far behind
//! (blocksOf), which an exact read takes as they are and reads the rest (LeasedLog.timeExtent).
module domain.time_search;

import domain.index.match_scan : scanBlockLength;
import domain.index.record_store : Records;
import domain.index.time_summary : TimeBlock, TimeBlocks;
import domain.time_column : TimeColumn;
import log_core.log_message : TimeKind;

//! @brief The records of a log by their time in a column. Read from any thread, as the
//! records are
struct TimeSearch
{
    private Records _records;
    private TimeColumn _column;
    private TimeBlocks _blocks; // of the column; exists() false: no summary of it

    this(Records records, TimeColumn column) nothrow @nogc
    {
        _records = records;
        _column = column;
        const blocks = blocksOf(records, column);
        // A summary far behind the records (a pass builds it as it loads them) leaves them to a sample
        if (blocks.exists && records.length - blocks.length * blocks.blockLength <= summaryTail)
            _blocks = blocks;
    }

    //! @returns true if the search goes by the time summary of the records: of the column, and
    //!   no more than summaryTail records after its blocks
    bool summarized() const pure nothrow @nogc
    {
        return _blocks.exists;
    }

    //! @brief Whether the times of the records never decrease: exactly by the summary (its
    //! blocks, then the records after them), else by a sample of `samples` records evenly spread
    //! @param sampled - called before each record read: it may throw to stop
    bool inOrder(size_t samples, scope void delegate() sampled) const
    {
        if (!summarized)
            return sampleInOrder(samples, sampled);
        if (!_blocks.ordered)
            return false;
        long first, last;
        bool inOrder;
        extent(first, last, inOrder, sampled);
        return inOrder;
    }

    //! inOrder by a sample of `samples` records evenly spread, decoded
    private bool sampleInOrder(size_t samples, scope void delegate() sampled) const
    {
        import log_core.log_message : LogMessage;

        const n = _records.length - _records.first;
        LogMessage!wchar msg;
        long previous = long.min;
        foreach (i; 0 .. samples < n ? samples : n)
        {
            const record = _records.first + (samples < n ? i * (n - 1) / (samples - 1) : i);
            sampled();
            long time;
            if (!_column.timeAt(_records, record, msg, time))
                continue;
            if (time < previous)
                return false;
            previous = time;
        }
        return true;
    }

    //! @brief The first record whose time is at or past `time` (`after`: past it) of records in
    //! order (inOrder), records.length if none. A record without a time is passed for the next
    //! one with a time
    //! @param sampled - called before each record read: it may throw to stop
    //! @returns false if there is no answer by search: without the summary, a run of more than
    //!   probeRecords records without a time (a scan finds it then)
    bool firstReaching(long time, bool after, out size_t found, scope void delegate() sampled) const
    {
        if (!summarized)
        {
            import log_core.log_message : LogMessage;

            LogMessage!wchar msg;
            return firstIn(_records.first, _records.length, time, after, probeRecords, found, sampled,
                (size_t record, out long t) => _column.timeAt(_records, record, msg, t));
        }
        // The block of the first time reaching it, or the records after the blocks
        const block = _blocks.firstReaching(time, after);
        const begin = block < _blocks.length ? block * _blocks.blockLength : tailStart;
        const end = block < _blocks.length ? begin + _blocks.blockLength : _records.length;
        firstIn(begin, end, time, after, size_t.max, found, sampled,
            (size_t record, out long t) => _records.timeOf(record, t));
        if (found == end)
            found = _records.length; // none: a block reaching it has it
        return true;
    }

    //! @brief firstReaching among the records [begin, end), `end` if none, their times by `timeAt`
    //! @returns false past `probe` records without a time in a row
    private static bool firstIn(size_t begin, size_t end, long time, bool after, size_t probe, out size_t found,
        scope void delegate() sampled, scope bool delegate(size_t record, out long t) timeAt)
    {
        size_t lo = begin, hi = end;
        found = end;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            size_t at = mid;
            long t;
            for (;; ++at)
            {
                if (at == hi)
                    break;
                sampled();
                if (timeAt(at, t))
                    break;
                if (at + 1 - mid == probe)
                    return false;
            }
            if (at == hi)
            {
                hi = mid; // no time in [mid, hi): the answer, if any, is before
                continue;
            }
            if (after ? t > time : t >= time)
            {
                found = at;
                hi = mid;
            }
            else
                lo = at + 1;
        }
        return true;
    }

    //! @brief The runs of records, in order, that hold every record with a time in one of
    //! `windows` (in order, apart): a run `sure` has only such records; the others are checked
    //! record by record. Exact only: by the summary of records in order (inOrder by it, once),
    //! found by search for each window, sure where every record of a block has a time; out of
    //! order, the blocks that cross a window (a binary search of the windows each) and the
    //! records after the blocks; without the summary all the records (a sample that says the
    //! records are in order is not trusted). Of the axis only (axis())
    //! @param sampled - called before each record read: it may throw to stop
    //! @param mergeGap - out of order, runs this many records apart or closer are one: the records
    //!   between them are scanned, not skipped (a short run alone would be a block of a scan alone)
    TimeRun[] spanRuns(const(TimeInterval)[] windows, scope void delegate() sampled,
        size_t mergeGap = scanBlockLength) const
    {
        assert(axis);
        const n = _records.length;
        TimeRun[] runs;
        void add(size_t begin, size_t end, bool sure, size_t gap = 0)
        {
            if (runs.length && runs[$ - 1].sure == sure && begin - runs[$ - 1].end <= gap)
                runs[$ - 1].end = end;
            else
                runs ~= TimeRun(begin, end, sure);
        }

        if (windows.length == 0 || _records.first == n)
            return null;
        if (!summarized)
            return [TimeRun(_records.first, n, false)];
        const blockLength = _blocks.blockLength, tail = tailStart;
        if (!inOrder(0, sampled))
        {
            foreach (i; 0 .. _blocks.length)
                if (crossesAny(_blocks[i], windows))
                    add(i * blockLength, (i + 1) * blockLength, false, mergeGap);
            if (tail < n)
                add(tail, n, false, mergeGap);
            return runs;
        }
        foreach (window; windows)
        {
            assert(window.first <= window.last);
            size_t first, end;
            firstReaching(window.first, false, first, sampled);
            firstReaching(window.last, true, end, sampled);
            for (size_t record = first; record < end;)
            {
                if (record >= tail)
                {
                    add(record, end, false);
                    break;
                }
                const block = record / blockLength;
                const blockEnd = (block + 1) * blockLength < end ? (block + 1) * blockLength : end;
                add(record, blockEnd, _blocks[block].timed == blockLength);
                record = blockEnd;
            }
        }
        return runs;
    }

    // Whether a record of `block` may have a time in one of `windows` (in order, apart)
    private static bool crossesAny(in TimeBlock block, const(TimeInterval)[] windows) pure nothrow @nogc
    {
        // The first window that ends at or past the least time of the block
        size_t lo = 0, hi = windows.length;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (windows[mid].last < block.min)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo < windows.length && block.crosses(windows[lo].first, windows[lo].last);
    }

    //! @returns true if the column is the first Time column of the records: the one their
    //!   time summary and Records.timeOf read (the axis of the record sets)
    bool axis() const pure nothrow @nogc
    {
        import log_core.column_lookup : firstTimeColumn;

        const columns = _records.columns;
        const at = firstTimeColumn(columns);
        return at >= 0 && columns[at].id == _column.info.id;
    }

    //! @brief The time of the first (Edge.first) or the last (Edge.last) record with one of the
    //! records [from, to) left (not the least or the most): the whole blocks of the summary among them
    //! from the summary, the other records one by one (Records.timeOf), not decoded. Of the axis
    //! only (axis())
    //! @param sampled - called before each record read: it may throw to stop
    //! @returns false if no record of them has a time
    bool edgeTime(size_t from, size_t to, Edge edge, out long time, scope void delegate() sampled) const
    {
        assert(axis);
        if (to > _records.length)
            to = _records.length;
        if (from < _records.first)
            from = _records.first;
        if (from >= to)
            return false;
        // The whole blocks of the summary within them (none without it), the records around them one by one
        const whole = _blocks.wholeBlocks(from, to);
        if (whole.empty)
            return recordTime(from, to, edge, time, sampled);
        const firstBlock = whole.first, endBlock = whole.end;
        const blocksFrom = whole.recordsFrom, blocksTo = whole.recordsTo;
        if (edge == Edge.first)
        {
            if (recordTime(from, blocksFrom, edge, time, sampled))
                return true;
            foreach (i; firstBlock .. endBlock)
                if (_blocks[i].timed != 0)
                {
                    time = _blocks[i].first;
                    return true;
                }
            return recordTime(blocksTo, to, edge, time, sampled);
        }
        if (recordTime(blocksTo, to, edge, time, sampled))
            return true;
        foreach_reverse (i; firstBlock .. endBlock)
            if (_blocks[i].timed != 0)
            {
                time = _blocks[i].last;
                return true;
            }
        return recordTime(from, blocksFrom, edge, time, sampled);
    }

    //! @brief The least and the most time of the records: the blocks of the summary by it, the
    //! records after them one by one (Records.timeOf), not decoded. By the summary only (summarized())
    //! @param sampled - called before each record read: it may throw to stop
    //! @returns false if no record has a time
    bool extent(out long min, out long max, scope void delegate() sampled) const
    {
        bool inOrder;
        return extent(min, max, inOrder, sampled);
    }

    //! @brief extent and whether the times of the records never decrease (the blocks of the summary
    //! ordered, the records after them going on from the last of the blocks), in one read of the
    //! records after the blocks
    //! @param inOrder - true if no record has a time too
    bool extent(out long min, out long max, out bool inOrder, scope void delegate() sampled) const
    {
        assert(summarized);
        bool any = _blocks.extent(min, max);
        inOrder = _blocks.ordered;
        long last; // of the records read so far, from the last of the blocks
        _blocks.lastTime(last);
        foreach (record; tailStart .. _records.length)
        {
            sampled();
            long time;
            if (!_records.timeOf(record, time))
                continue;
            if (any && time < last)
                inOrder = false;
            if (!any || time < min)
                min = time;
            if (!any || time > max)
                max = time;
            last = time;
            any = true;
        }
        return any;
    }

    // The time of the first or the last record of [from, to) with one, read one by one
    private bool recordTime(size_t from, size_t to, Edge edge, out long time, scope void delegate() sampled) const
    {
        if (edge == Edge.first)
        {
            foreach (record; from .. to)
            {
                sampled();
                if (_records.timeOf(record, time))
                    return true;
            }
        }
        else
            foreach_reverse (record; from .. to)
            {
                sampled();
                if (_records.timeOf(record, time))
                    return true;
            }
        return false;
    }

    //! The first record after the blocks of the summary
    private size_t tailStart() const pure nothrow @nogc
    {
        return _blocks.length * _blocks.blockLength;
    }
}

//! @returns the blocks of the time summary of `records` if it is of `column`, however far behind
//!   them it is (TimeSearch leaves one far behind to a sample, an exact read takes its blocks and
//!   reads the rest); none else (TimeBlocks.init). From any thread, as the records
TimeBlocks blocksOf(Records records, in TimeColumn column) nothrow @nogc
{
    const blocks = records.timeBlocks;
    assert(records.first == 0 || !blocks.exists, "the blocks count from the first record of the log");
    return blocks.exists && records.columns[blocks.column].id == column.info.id ? blocks : TimeBlocks.init;
}

//! The least and the most time of the records of a log in its first Time column (timeFactsOf)
struct TimeRange
{
    long min; //!< ns, of `kind`; of times with no date with their day (Records.timeOf): the day is not written
    long max; //!< ditto
    TimeKind kind; //!< of the column
}

//! Whether the times of a log go in order, as far as its time summary knows it (timeFactsOf)
enum TimeOrder
{
    unknown, //!< not told: the summary doesn't cover the log, and no place found
    inOrder, //!< the times never decrease
    notInOrder, //!< some record goes back
    noTime, //!< no record has a time (an empty log too): the summary and the records read after it tell all the log
}

//! What the time summary tells of a log (timeFactsOf)
struct TimeFacts
{
    TimeRange range; //!< its least and its most time
    TimeOrder order;

    //! The order the window tells (the File Info): in order if the document knows its records go by time
    //! (`alreadyByTime`: OrderUnavailable.alreadyByTime, a sort may have found it the summary can't), else `order`
    TimeOrder orderKnown(bool alreadyByTime) const pure nothrow @nogc
    {
        return alreadyByTime ? TimeOrder.inOrder : order;
    }
}

//! What timeFactsOf reads of a log
enum FactsBy
{
    records, //!< the blocks of the summary and the records after them, while those are no more than summaryTail
    //! the blocks so far: of a log still loading (its last part is summarized after the load is told: the records
    //! would be read again at every step of it)
    blocksSoFar,
    allBlocks, //!< the blocks, all there will be: of a lost source (nothing read of it any more is trusted)
}

//! @brief The time range of `records` in their first Time column and whether their times go in order, as far as their time
//! summary knows them, in one read of the records after its blocks (TimeSearch.extent). While the summary is behind the
//! records by more than summaryTail (the pass of the records catches up: LogIndex.runPass), by its blocks alone, whatever
//! `by`. The order is exact when the records are read, and by allBlocks as far as they go; by the blocks so far only a place
//! found is a fact (notInOrder), the records they don't cover may go back (unknown)
//! @returns false if the range is not known: no Time column, no summary (a stream, one that failed to grow), no time in what
//!   it covers; the order is then noTime if the records were read, else unknown
bool timeFactsOf(Records records, FactsBy by, out TimeFacts facts)
{
    import domain.time_column : NoTimeColumn;

    TimeColumn column; // the first Time column (an empty id): the one of the summary
    if (TimeColumn.find(records.columns, "", column) != NoTimeColumn.none)
        return false;
    const blocks = blocksOf(records, column);
    if (!blocks.exists)
        return false;
    facts.range.kind = column.info.timeKind;
    const search = TimeSearch(records, column);
    if (by == FactsBy.records && search.summarized)
    {
        bool inOrder;
        const any = search.extent(facts.range.min, facts.range.max, inOrder, () {});
        facts.order = !any ? TimeOrder.noTime : inOrder ? TimeOrder.inOrder : TimeOrder.notInOrder;
        return any;
    }
    if (!blocks.extent(facts.range.min, facts.range.max))
        return false;
    facts.order = !blocks.ordered ? TimeOrder.notInOrder : by == FactsBy.allBlocks ? TimeOrder.inOrder : TimeOrder.unknown;
    return true;
}

@("timeFactsOf: times with no date go on past midnight, records late over it too")
unittest
{
    import formats.registry : createFormat;
    import log_core.log_format : FormatChoice;

    // The minutes from the least time to the most, by blocks of 2 records
    static long lengthOf(string[] times, FactsBy by = FactsBy.records)
    {
        auto choice = FormatChoice("custom-text");
        choice.lineTemplate = "{time:clock} {rest}";
        string text;
        foreach (time; times)
            text ~= time ~ " up\n";
        auto store = storeOf(new TestSource(text), createFormat(choice, null), TimeSummaryOptions(2));
        summarizeTimes(store);
        TimeFacts facts;
        assert(timeFactsOf(store.records, by, facts) && facts.range.kind == TimeKind.LocalNoDate);
        return (facts.range.max - facts.range.min) / (60 * second);
    }

    assert(lengthOf(["10:02:00", "10:01:00", "10:05:00"]) == 4, "one day: the least and the most");
    assert(lengthOf(["22:00:00", "23:59:00", "00:01:00", "03:10:00"]) == 310, "between blocks");
    assert(lengthOf(["22:00:00", "00:01:00", "03:10:00"]) == 310, "within one, and after them");
    assert(lengthOf(["22:00:00", "23:00:00", "03:10:00"], FactsBy.blocksSoFar) == 60, "the blocks alone");
    assert(lengthOf(["22:00:00", "23:59:00", "00:01:00", "23:58:00"]) == 121, "the last one late");
    assert(lengthOf(["00:01:00", "23:59:00", "00:02:00", "10:00:00"]) == 601, "the second one late");
}

//! @brief Whether the times of the records of a log never go back, exactly: the order of the menu of a tab
//! (OrderUnavailable.alreadyByTime) and of the File Info (timeFactsOf tells the same). By the time summary (built by the
//! passes of a file as they load it, LogIndex.runPass) and the records after its blocks, read one by one
//! (Records.timeOf). Asked again as the log grows, it reads each of them once. Records are only added between the calls
//! (a log whose head goes is not asked).
//! The time of a record read may be another one later where the times have no date: a step back that was taken for a new
//! day turns out records come late (index/clock_days). What it read stays true all the same: the record that tells so
//! has a time of the day before, so it goes back from the last one read, and the records are out of order either way
struct TimeOrderReader
{
    private size_t _read; // the records before this one never go back
    private long _last; // of the records read: the time of the last one with a time
    private bool _any; // some of them has a time
    private bool _back; // a step back was found: they are out of order for good

    //! @param records - those of the call before and more
    //! @param tailRead - the records after the blocks, not read before, it reads at most: a log being written is told
    //!   while its summary is a little behind (a trial value, as summaryTail)
    //! @returns inOrder: the blocks and the records after them never go back, and some has a time;
    //!   notInOrder: a step back found, in the blocks (a fact however far behind they are: they never change) or after
    //!   them; noTime: no record has a time (an empty log too); unknown: no Time column, no summary, more than
    //!   `tailRead` records to read
    TimeOrder orderOf(Records records, size_t tailRead = summaryTail)
    {
        import domain.time_column : NoTimeColumn;

        TimeColumn column; // the first Time column (an empty id): the one of the summary
        if (TimeColumn.find(records.columns, "", column) != NoTimeColumn.none)
            return TimeOrder.unknown;
        const blocks = blocksOf(records, column);
        if (!blocks.exists)
            return TimeOrder.unknown;
        if (_back || !blocks.ordered) // O(1) (TimeSummary.ordered)
            return TimeOrder.notInOrder;
        const tail = blocks.length * blocks.blockLength; // the first record after the blocks
        if (tail > _read)
        {
            _any = blocks.lastTime(_last);
            _read = tail;
        }
        if (records.length - _read > tailRead)
            return TimeOrder.unknown;
        for (; _read < records.length; ++_read)
        {
            long time;
            if (!records.timeOf(_read, time))
                continue;
            if (_any && time < _last)
            {
                _back = true;
                return TimeOrder.notInOrder;
            }
            _last = time;
            _any = true;
        }
        return _any ? TimeOrder.inOrder : TimeOrder.noTime;
    }
}

//! Which record of some a search by time takes: the first or the last one (by number)
enum Edge
{
    first,
    last,
}

//! A span of time: from `first` to `last`, both included, ns. Its ends were from and to until 2026-12-20: from and
//! to is a range whose to is excluded everywhere else (docs/stories/top-messages-pages.md)
struct TimeInterval
{
    long first;
    long last;
}

//! Records [begin, end) of a log in a row, of TimeSearch.spanRuns
struct TimeRun
{
    size_t begin;
    size_t end;
    bool sure; //!< every record of it has a time in the span: none needs checking
}

//! The most records after the blocks of a summary a search reads by their time alone: past
//! them it takes a sample and decodes (the summary lags behind: the pass of the records builds it as it goes).
//! A trial value
enum size_t summaryTail = 65_536;

//! The most records without a time a search passes for one with a time, without the summary
enum size_t probeRecords = 1000;

version (unittest)
{
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : storeOf, summarizeTimes, TestSource;
    import domain.index.time_summary : TimeSummaryOptions;

    private enum long none = long.min; // a record of no time, in the lists of the tests

    private enum long second = 1_000_000_000;

    //! Records of candump lines at the times, in seconds, blocks of 2 records; no summary with
    //! `summary` false, a summary of no block built yet with `built` false
    private Records recordsOf(const(long)[] times, bool summary = true, bool built = true)
    {
        import formats.can.candump : CandumpFormat;
        import std.format : format;

        string text;
        foreach (t; times)
            text ~= t == none ? "no time\n" : format!"(%s.000000) can0 123#00\n"(t);
        // A summary of no block at all is of no use from the first one
        auto store = storeOf(new TestSource(text), new CandumpFormat(), TimeSummaryOptions(2, summary ? size_t.max : 0));
        if (built)
            summarizeTimes(store);
        return store.records;
    }

    private TimeSearch searchOf(const(long)[] times, bool summary = true)
    {
        auto records = recordsOf(times, summary);
        TimeColumn column;
        TimeColumn.find(records.columns, "", column);
        return TimeSearch(records, column);
    }

    //! The order of `records`, read anew
    private TimeOrder timeOrderOf(Records records, size_t tailRead = summaryTail)
    {
        TimeOrderReader reader;
        return reader.orderOf(records, tailRead);
    }
}

@("TimeSearch.inOrder: by the summary exactly, its blocks and the records after them")
unittest
{
    import domain.index.test_store : canLines, scanRest;
    import formats.can.candump : CandumpFormat;

    assert(searchOf([1, 2, none, 3, 3, 5, 6]).summarized);
    assert(searchOf([1, 2, none, 3, 3, 5, 6]).inOrder(2, () {}));
    assert(!searchOf([1, 2, 4, 3, 5, 6, 7]).inOrder(2, () {}), "within a block: a sample of 2 would miss it");
    assert(!searchOf([1, 2, 3, 4, 5, 6, 4]).inOrder(2, () {}), "at the seam with the records after the blocks");
    // Among the records after the blocks
    auto source = new TestSource(canLines([1, 2]));
    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(2));
    summarizeTimes(store);
    source.write(canLines([3, 5, 4]));
    scanRest(store);
    TimeColumn column;
    TimeColumn.find(store.records.columns, "", column);
    const after = TimeSearch(store.records, column);
    assert(after.summarized && !after.inOrder(2, () {}));
    assert(searchOf([none, none, none]).inOrder(2, () {}), "no time at all");
}

@("TimeSearch.inOrder: without the summary, by a sample")
unittest
{
    const search = searchOf([1, 2, 4, 3, 5, 6, 7], false);
    assert(!search.summarized);
    assert(search.inOrder(2, () {}), "the first and the last only");
    assert(!search.inOrder(7, () {}));
}

@("TimeSearch.firstReaching: the first record at or past a time, by the summary or without it")
unittest
{
    foreach (summary; [true, false])
    {
        const search = searchOf([1, 2, none, 4, 4, 6, 7], summary);
        size_t found;
        bool first(long t, bool after)
        {
            assert(search.firstReaching(t * second, after, found, () {}));
            return true;
        }

        assert(first(0, false) && found == 0);
        assert(first(2, false) && found == 1);
        assert(first(2, true) && found == 3, "a record of no time passed");
        assert(first(4, false) && found == 3);
        assert(first(4, true) && found == 5);
        assert(first(7, false) && found == 6, "in the records after the blocks");
        assert(first(7, true) && found == 7, "none");
    }
}

@("TimeSearch.firstReaching: without the summary, no answer past probeRecords records without a time")
unittest
{
    long[] times = [1];
    foreach (_; 0 .. 2 * probeRecords)
        times ~= none;
    times ~= 5;
    size_t found;
    assert(!searchOf(times, false).firstReaching(5 * second, false, found, () {}), "a scan finds it then");
    assert(searchOf(times).firstReaching(5 * second, false, found, () {}) && found == times.length - 1,
        "the summary reads a block without decoding");
}

@("TimeSearch.firstReaching: by the summary, only the records of one block and those after the blocks are read")
unittest
{
    const search = searchOf([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);
    size_t reads, found;
    assert(search.firstReaching(4 * second, false, found, () { ++reads; }) && found == 3);
    assert(reads <= 2, "a block of 2");
    reads = 0;
    assert(search.firstReaching(11 * second, false, found, () { ++reads; }) && found == 10);
    assert(reads <= 1, "the record after the blocks");
}

@("TimeSearch: a summary that leaves more than summaryTail records after its blocks is not used")
unittest
{
    import domain.index.test_store : scanRest;
    import formats.can.candump : CandumpFormat;
    import std.format : format;

    auto source = new TestSource("(1.000000) can0 123#00\n(2.000000) can0 123#00\n");
    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(2));
    summarizeTimes(store);
    string more;
    foreach (i; 0 .. summaryTail)
        more ~= format!"(%s.000000) can0 123#00\n"(i + 3);
    source.write(more);
    scanRest(store);
    TimeColumn column;
    TimeColumn.find(store.records.columns, "", column);
    assert(TimeSearch(store.records, column).summarized, "summaryTail records after the blocks");
    source.write("(0.000000) can0 123#00\n");
    scanRest(store);
    assert(!TimeSearch(store.records, column).summarized, "one more: a sample and decoding");
}

@("blocksOf: the blocks of the summary of the column, however far behind; none of no summary")
unittest
{
    import domain.index.test_store : canLines, scanRest;
    import formats.can.candump : CandumpFormat;

    auto source = new TestSource(canLines([1, 2, 3, 4]));
    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(2));
    summarizeTimes(store);
    auto more = new double[summaryTail + 10];
    more[] = 5;
    source.write(canLines(more));
    scanRest(store);
    TimeColumn column;
    TimeColumn.find(store.records.columns, "", column);
    assert(!TimeSearch(store.records, column).summarized, "far behind");
    assert(blocksOf(store.records, column).length == 2, "its blocks all the same");
    auto unsummarized = storeOf(new TestSource(canLines([1, 2])), new CandumpFormat(), TimeSummaryOptions(2, 0));
    summarizeTimes(unsummarized);
    assert(!blocksOf(unsummarized.records, column).exists, "no summary");
}

@("TimeSearch.edgeTime: the first or the last timed record of a run, not the least or the most; summary or not")
unittest
{
    foreach (summary; [true, false])
    {
        const search = searchOf([none, 4, 2, 9, none, 7, 6, none], summary);
        long time;
        bool at(size_t from, size_t to, Edge edge, long seconds)
        {
            return search.edgeTime(from, to, edge, time, () {}) && time == seconds * second;
        }

        assert(at(0, 8, Edge.first, 4) && at(0, 8, Edge.last, 6), "the first and the last, not the least or the most");
        assert(at(0, size_t.max, Edge.last, 6), "to past the records: to their end");
        assert(at(3, 8, Edge.first, 9), "from the middle of a block");
        assert(at(1, 3, Edge.last, 2), "to the middle of a block");
        assert(at(0, 6, Edge.last, 7) && at(0, 5, Edge.last, 9) && at(0, 4, Edge.last, 9));
        assert(at(5, 6, Edge.first, 7) && at(5, 6, Edge.last, 7), "one record");
        assert(!search.edgeTime(0, 1, Edge.last, time, () {}) && !search.edgeTime(4, 5, Edge.first, time, () {}));
        assert(!search.edgeTime(5, 5, Edge.first, time, () {}), "no record");
        assert(!searchOf([none, none, none], summary).edgeTime(0, 3, Edge.first, time, () {}));
        assert(!searchOf([], summary).edgeTime(0, 0, Edge.last, time, () {}));
    }
}

@("TimeSearch.edgeTime: by the summary, the whole blocks of a run are not read")
unittest
{
    size_t reads;
    long time;
    const timeless = searchOf([none, none, none, none, 5, 6, 7]);
    assert(timeless.edgeTime(0, 7, Edge.first, time, () { ++reads; }) && time == 5 * second);
    assert(reads == 0, "the first of a block is in the summary");
    reads = 0;
    assert(timeless.edgeTime(1, 7, Edge.first, time, () { ++reads; }) && time == 5 * second);
    assert(reads == 1, "the record of a block cut, then the summary");
    reads = 0;
    assert(searchOf([1, 2, 3, 7, none, none, none]).edgeTime(0, 7, Edge.last, time, () { ++reads; })
        && time == 7 * second);
    assert(reads == 1, "the record after the blocks, the block of no time by the summary");
}

@("TimeSearch.extent: the least and the most time, not the first and the last; the blocks by the summary, the rest read")
unittest
{
    long min, max;
    size_t reads;
    assert(searchOf([4, 2, none, 9, 7, 6, 1]).extent(min, max, () { ++reads; }) && min == 1 * second && max == 9 * second);
    assert(reads == 1, "the record after the blocks only");
    assert(searchOf([4, 2, 9, 7, 5]).extent(min, max, () {}) && min == 2 * second && max == 9 * second,
        "the record after the blocks within them");
    assert(searchOf([3]).extent(min, max, () {}) && min == 3 * second && max == 3 * second, "no block: the records read");
    assert(!searchOf([none, none, none]).extent(min, max, () {}), "no time");
    assert(!searchOf([]).extent(min, max, () {}), "no record");
}

@("timeFactsOf: by the summary and the records after it, by its blocks alone if asked; none without a summary or a time")
unittest
{
    TimeFacts facts;
    assert(timeFactsOf(recordsOf([4, 2, none, 9, 1]), FactsBy.records, facts) && facts.range.min == 1 * second && facts.range.max == 9 * second);
    assert(facts.range.kind == TimeKind.Absolute, "the kind of the column");
    assert(timeFactsOf(recordsOf([4, 2, none, 9, 1]), FactsBy.blocksSoFar, facts) && facts.range.min == 2 * second && facts.range.max == 9 * second,
        "blocks only (lost, loading): the record after the blocks is not read");
    assert(!timeFactsOf(recordsOf([none, none, 3]), FactsBy.blocksSoFar, facts), "blocks only, no time in the blocks");
    assert(!timeFactsOf(recordsOf([1, 2, 3], false), FactsBy.records, facts), "a summary that failed to grow");
    assert(!timeFactsOf(recordsOf([none, none, none]), FactsBy.records, facts) && facts.order == TimeOrder.noTime);
    assert(!timeFactsOf(Records.init, FactsBy.records, facts), "no record, no column");
}

@("timeFactsOf: a summary behind the records, by its blocks alone")
unittest
{
    import domain.index.test_store : scanRest;
    import formats.can.candump : CandumpFormat;
    import std.format : format;

    auto source = new TestSource("(5.000000) can0 123#00\n(7.000000) can0 123#00\n");
    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(2));
    summarizeTimes(store);
    string more;
    foreach (i; 0 .. summaryTail + 1)
        more ~= format!"(%s.000000) can0 123#00\n"(i + 100);
    source.write(more);
    scanRest(store);
    TimeFacts facts;
    assert(timeFactsOf(store.records, FactsBy.records, facts) && facts.range.min == 5 * second && facts.range.max == 7 * second,
        "the records after the blocks wait for the summary");
}

@("TimeSearch.extent: the order of the times is told by the same read of the records after the blocks")
unittest
{
    long min, max;
    bool inOrder;
    assert(searchOf([1, 2, none, 3, 3, 5, 6]).extent(min, max, inOrder, () {}) && min == 1 * second && max == 6 * second && inOrder);
    assert(searchOf([1, 2, 4, 3, 5, 6, 7]).extent(min, max, inOrder, () {}) && !inOrder, "within a block");
    assert(searchOf([1, 2, 3, 4, 2, 6, 7]).extent(min, max, inOrder, () {}) && !inOrder, "at a seam of the blocks");
    assert(searchOf([1, 2, 3, 4, 5, 6, 4]).extent(min, max, inOrder, () {}) && !inOrder && min == 1 * second && max == 6 * second,
        "a record after the blocks goes back");
    assert(searchOf([1, 2, 3, 4, 5, 6, none, 2]).extent(min, max, inOrder, () {}) && !inOrder, "past a record of no time");
    assert(!searchOf([none, none, none]).extent(min, max, inOrder, () {}) && inOrder, "no time at all: in order");
}

@("TimeFacts.orderKnown: in order once the document knows its records go by time, whatever the summary tells")
unittest
{
    assert(TimeFacts(TimeRange.init, TimeOrder.unknown).orderKnown(true) == TimeOrder.inOrder, "a sort found it");
    assert(TimeFacts(TimeRange.init, TimeOrder.unknown).orderKnown(false) == TimeOrder.unknown);
    assert(TimeFacts(TimeRange.init, TimeOrder.notInOrder).orderKnown(false) == TimeOrder.notInOrder);
}

@("TimeOrderReader: exact while the summary covers the full blocks, the records after them read; a step back in the blocks is told at once")
unittest
{
    assert(timeOrderOf(recordsOf([1, 2, none, 3, 3, 5, 6])) == TimeOrder.inOrder, "equal times and a record of no time");
    assert(timeOrderOf(recordsOf([1, 2, 4, 3, 5, 6])) == TimeOrder.notInOrder, "within a block");
    assert(timeOrderOf(recordsOf([1, 2, 3, 4, 2, 6])) == TimeOrder.notInOrder, "at a seam of the blocks");
    assert(timeOrderOf(recordsOf([1, 2, 3, 4, 5, 6, 4])) == TimeOrder.notInOrder, "a record after the blocks goes back");
    assert(timeOrderOf(recordsOf([1, 2, 3, 4], true, false)) == TimeOrder.inOrder,
        "a few records after the blocks, the summary behind them: read");
    assert(timeOrderOf(recordsOf([1, 2, 3, 4], true, false), 3) == TimeOrder.unknown, "more of them than read");
    assert(timeOrderOf(recordsOf([1, 2, 4, 3, 5, 6], true, false), 4) == TimeOrder.unknown,
        "past them not read either: not told");
    assert(timeOrderOf(recordsOf([1, 2, 3, 4], false)) == TimeOrder.unknown, "no summary");
    assert(timeOrderOf(recordsOf([none, none, none])) == TimeOrder.noTime, "no time at all, the summary of all the log");
    assert(timeOrderOf(recordsOf([none, none, none], true, false)) == TimeOrder.noTime, "nor after its blocks");
    assert(timeOrderOf(recordsOf([none, none, none], true, false), 2) == TimeOrder.unknown, "more of them than read");
    assert(timeOrderOf(Records.init) == TimeOrder.unknown, "no record, no column");
}

@("TimeOrderReader: a log that grows is told as one that reads all of it anew tells it, the summary up to its end or behind")
unittest
{
    import std.format : format;

    foreach (times; [[1L, 2, 3, 3, 5, 6, 7], [1L, 2, 4, 3, 5, 6, 7], [none, none, none, 2, 3, none, 1], [none, 5, none, none, 4, 6, 7]])
        foreach (builtFrom; 0 .. times.length + 1) // its blocks there from so many records on
        {
            TimeOrderReader reader;
            foreach (count; 1 .. times.length + 1)
            {
                const records = recordsOf(times[0 .. count], true, count >= builtFrom);
                assert(reader.orderOf(records) == timeOrderOf(records), format("%s, %s of them", times, count));
            }
        }
}

@("TimeOrderReader: a log of times with no date that grows is told so too, a day taken back by the records after it")
unittest
{
    import domain.index.test_store : scanRest;
    import log_core.log_format : FormatChoice;
    import formats.custom_text.format : customTextFormatInfo;
    import formats.registry : createFormat;
    import std.format : format;

    FormatChoice choice = FormatChoice(customTextFormatInfo.id);
    choice.lineTemplate = "{time:clock} {rest}";
    foreach (clocks; [["10:00:00", "08:30:00", "10:00:10", "10:01:00"], ["12:00:00", "10:00:00", "12:00:00"],
            ["22:00:00", "03:00:00", "04:00:00", "05:30:00"], ["23:59:00", "00:01:00", "23:59:30", "00:02:00"]])
        foreach (summarized; [false, true])
        {
            string all;
            foreach (clock; clocks)
                all ~= clock ~ " up\n";
            auto source = new TestSource(clocks[0] ~ " up\n");
            auto store = storeOf(source, createFormat(choice, cast(const(ubyte)[]) all), TimeSummaryOptions(2));
            TimeOrderReader reader;
            foreach (i; 0 .. clocks.length)
            {
                if (i)
                {
                    source.write(clocks[i] ~ " up\n");
                    scanRest(store);
                }
                if (summarized)
                    summarizeTimes(store);
                assert(store.length == i + 1);
                assert(reader.orderOf(store.records) == timeOrderOf(store.records), format("%s, %s of them", clocks, i + 1));
            }
        }
}

@("TimeOrderReader: the order the File Info tells (timeFactsOf) wherever both tell one")
unittest
{
    foreach (times; [[1L, 2, 3, 4, 5], [1L, 2, 4, 3, 5], [1L, 2, 3, 4, 5, 7, 6], [1L, none, 2, 2, 3]])
        foreach (built; [true, false])
        {
            const records = recordsOf(times, true, built);
            TimeFacts facts;
            if (timeFactsOf(records, FactsBy.records, facts))
                assert(facts.order == timeOrderOf(records));
        }
}

@("timeFactsOf: the range and the order by the summary, the blocks alone only a place found, or all there is")
unittest
{
    TimeFacts facts;
    assert(timeFactsOf(recordsOf([1, 2, 3, 4]), FactsBy.records, facts) && facts.order == TimeOrder.inOrder
        && facts.range.min == 1 * second && facts.range.max == 4 * second);
    assert(timeFactsOf(recordsOf([1, 2, 4, 3, 1, 6, 7]), FactsBy.records, facts) && facts.order == TimeOrder.notInOrder);
    assert(timeFactsOf(recordsOf([1, 2, 3, 4, 5, 7, 6]), FactsBy.records, facts) && facts.order == TimeOrder.notInOrder,
        "after the blocks");
    assert(timeFactsOf(recordsOf([1, 2, 4, 3, 1, 6, 5]), FactsBy.blocksSoFar, facts) && facts.order == TimeOrder.notInOrder);
    assert(timeFactsOf(recordsOf([1, 2, 3, 4, 5, 7, 6]), FactsBy.blocksSoFar, facts) && facts.order == TimeOrder.unknown,
        "by the blocks alone 6 after 7 is not seen: not told");
    assert(timeFactsOf(recordsOf([1, 2, 3, 4]), FactsBy.blocksSoFar, facts) && facts.order == TimeOrder.unknown,
        "by the blocks alone, loading");
    assert(timeFactsOf(recordsOf([1, 2, 3, 4]), FactsBy.allBlocks, facts) && facts.order == TimeOrder.inOrder
        && facts.range.max == 4 * second, "the blocks are all there is: a lost source");
    assert(!timeFactsOf(recordsOf([1, 2, 3], false), FactsBy.records, facts), "a summary that failed to grow");
    assert(!timeFactsOf(recordsOf([none, none, none]), FactsBy.records, facts), "no time");
    assert(!timeFactsOf(Records.init, FactsBy.records, facts), "no record, no column");
}

@("TimeSearch.spanRuns: in order by the summary, runs found by search, sure where every record has a time")
unittest
{
    const search = searchOf([1, 2, none, 4, 4, 6, 7]);
    size_t reads;
    assert(search.spanRuns([TimeInterval(2 * second, 4 * second)], () { ++reads; })
        == [TimeRun(1, 2, true), TimeRun(2, 4, false), TimeRun(4, 5, true)],
        "the block of a record without a time is checked record by record");
    assert(search.spanRuns([TimeInterval(8 * second, 9 * second)], () {}) == null, "past the end");
    assert(search.spanRuns([TimeInterval(6 * second, 7 * second)], () {}) == [TimeRun(5, 6, true), TimeRun(6, 7, false)],
        "the records after the blocks are checked");
    assert(search.spanRuns([TimeInterval(0, 1 * second), TimeInterval(6 * second, 7 * second)], () {})
        == [TimeRun(0, 1, true), TimeRun(5, 6, true), TimeRun(6, 7, false)], "several windows, in order");
    assert(search.spanRuns(null, () {}) == null);
}

@("TimeSearch.spanRuns: out of order, the blocks that cross a window and the records after them, to check")
unittest
{
    const search = searchOf([1, 9, 3, 4, 20, 21, 30, 31, 5, 6, 40, 41, 2]);
    assert(search.spanRuns([TimeInterval(4 * second, 6 * second)], () {}, 0)
        == [TimeRun(0, 4, false), TimeRun(8, 10, false), TimeRun(12, 13, false)], "blocks 2, 3 and 5 skipped");
    assert(search.spanRuns([TimeInterval(1 * second, 1 * second), TimeInterval(30 * second, 30 * second)], () {}, 0)
        == [TimeRun(0, 2, false), TimeRun(6, 8, false), TimeRun(12, 13, false)], "a block crossing any window");
    assert(search.spanRuns([TimeInterval(4 * second, 6 * second)], () {}, 4)
        == [TimeRun(0, 13, false)], "runs mergeGap apart or closer are one");
}

@("TimeSearch.spanRuns: without the summary, all of the records to check: no sample is trusted")
unittest
{
    const sampled = searchOf([1, 2, 4, 3, 5, 6, 7], false);
    assert(sampled.inOrder(2, () {}), "a sample would say in order");
    assert(sampled.spanRuns([TimeInterval(3 * second, 4 * second)], () {}) == [TimeRun(0, 7, false)]);
    assert(searchOf([], false).spanRuns([TimeInterval(0, 1)], () {}) == null);
}

@("TimeSearch.axis: a search of the first Time column, the one Records.timeOf reads")
unittest
{
    import log_core.log_format : ColumnInfo, ColumnKind;

    auto records = recordsOf([1, 2, 3]);
    const other = [ColumnInfo("other", "Other", ColumnKind.Time)];
    TimeColumn column;
    TimeColumn.find(other, "", column);
    assert(!TimeSearch(records, column).axis);
    assert(searchOf([1]).axis);
}

@("TimeSearch: the summary of another column than the one asked is not used")
unittest
{
    import log_core.log_format : ColumnInfo, ColumnKind;

    auto records = recordsOf([1, 2, 3]);
    const other = [ColumnInfo("other", "Other", ColumnKind.Time)];
    TimeColumn column;
    TimeColumn.find(other, "", column);
    assert(!TimeSearch(records, column).summarized);
}

version (unittest)
{
    //! A search of the records of a stream, those before `first` gone (trimmedCanStore): what reads
    //! one of them fails by the assert of Records
    private TimeSearch trimmedSearchOf(const(double)[] seconds, size_t first)
    {
        import domain.index.test_store : trimmedCanStore;

        auto records = trimmedCanStore(seconds, first).records;
        TimeColumn column;
        TimeColumn.find(records.columns, "", column);
        return TimeSearch(records, column);
    }
}

@("TimeSearch.inOrder: of a stream whose head went, a sample of the records left")
unittest
{
    const search = trimmedSearchOf([9, 1, 2, 4, 3, 5], 1);
    assert(!search.summarized, "a stream has no summary");
    size_t reads;
    assert(search.inOrder(2, () { ++reads; }) && reads == 2, "the first left and the last");
    assert(!search.inOrder(5, () {}), "all of those left: 4, then 3");
    assert(trimmedSearchOf([9, 1, 2, 3], 1).inOrder(10, () {}), "the record gone is not counted");
}

@("TimeSearch.firstReaching: of a stream whose head went, from the first record left")
unittest
{
    import domain.index.test_store : noTime;

    const search = trimmedSearchOf([1, 2, noTime, 4, 4, 6, 7], 2);
    size_t found;
    size_t first(long t, bool after)
    {
        assert(search.firstReaching(t * second, after, found, () {}));
        return found;
    }

    assert(first(0, false) == 3, "the first left with a time, though earlier ones reached it");
    assert(first(4, false) == 3 && first(4, true) == 5);
    assert(first(7, true) == 7, "none: the length");
}

@("TimeSearch.spanRuns: of a stream whose head went, all of the records left")
unittest
{
    const search = trimmedSearchOf([1, 2, 3, 4, 5], 2);
    assert(search.spanRuns([TimeInterval(1 * second, 3 * second)], () {}) == [TimeRun(2, 5, false)]);
}

@("TimeSearch.edgeTime: of a stream whose head went, among the records left of the run")
unittest
{
    import domain.index.test_store : noTime;

    const search = trimmedSearchOf([1, 2, noTime, 4, 5, 6], 2);
    long time;
    assert(search.edgeTime(0, 6, Edge.first, time, () {}) && time == 4 * second);
    assert(search.edgeTime(0, 6, Edge.last, time, () {}) && time == 6 * second);
    assert(!search.edgeTime(0, 3, Edge.last, time, () {}), "the one left has no time");
    assert(!search.edgeTime(0, 2, Edge.first, time, () {}), "all of the run gone");
}

@("TimeSearch: of a stream with no record left, nothing is found nor read")
unittest
{
    import domain.index.test_store : RingMemory;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : buildDltMessage;
    import log_core.log_message : maxRecordLength;

    // The last record goes once more bytes of no record follow it than a record can be
    const record = buildDltMessage();
    auto bytes = record.dup;
    bytes.length += 2 * maxRecordLength + 100; // zeros: no record
    auto ring = new RingMemory(bytes.length);
    ring.write(bytes);
    auto store = storeOf(ring, new DltFormat());
    store.trim(bytes.length);
    const records = store.records;
    assert(records.first == 1 && records.length == 1);

    TimeColumn column;
    TimeColumn.find(records.columns, "", column);
    const search = TimeSearch(records, column);
    size_t reads, found;
    long time;
    assert(search.inOrder(10, () { ++reads; }));
    assert(search.firstReaching(0, false, found, () { ++reads; }) && found == 1);
    assert(search.spanRuns([TimeInterval(0, long.max)], () { ++reads; }) is null);
    assert(!search.edgeTime(0, 1, Edge.first, time, () { ++reads; }));
    assert(reads == 0);
}
