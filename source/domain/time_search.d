//! The search of the records of a log by their time in a time column: whether the times go
//! in order, the first record at or past a time, the records that may lie in a span. Over the
//! time summary of the records (domain/index/time_summary) when it is of the column, the
//! records read by their time alone (Records.timeOf); over a sample and the decoded records
//! otherwise. What reads records by time (the MCP tool time_range, the record sets) calls it.
module domain.time_search;

import domain.index.match_scan : scanBlockLength;
import domain.index.record_store : Records;
import domain.index.time_summary : TimeBlocks;
public import domain.index.time_summary : RecordRun;
import domain.time_column : TimeColumn;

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
        const blocks = records.timeBlocks;
        // A summary far behind the records (built later, by a pass of its own) leaves them to a sample
        if (blocks.exists && records.columns[blocks.column].id == column.info.id
            && records.length - blocks.length * blocks.blockLength <= summaryTail)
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
        bool any; // a time before
        long last; // the last one
        foreach_reverse (i; 0 .. _blocks.length)
            if (_blocks[i].timed != 0)
            {
                any = true;
                last = _blocks[i].last;
                break;
            }
        foreach (record; tailStart .. _records.length)
        {
            sampled();
            long time;
            if (!_records.timeOf(record, time))
                continue;
            if (any && time < last)
                return false;
            any = true;
            last = time;
        }
        return true;
    }

    //! inOrder by a sample of `samples` records evenly spread, decoded
    private bool sampleInOrder(size_t samples, scope void delegate() sampled) const
    {
        import log_core.log_message : LogMessage;

        const n = _records.length;
        LogMessage!wchar msg;
        long previous = long.min;
        foreach (i; 0 .. samples < n ? samples : n)
        {
            const record = samples < n ? i * (n - 1) / (samples - 1) : i;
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
            return firstIn(0, _records.length, time, after, probeRecords, found, sampled,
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

    //! @brief The runs of records, in order, that may hold a time in [from, to]: by the summary,
    //! its blocks that do (TimeBlock.crosses) and the records after them; else all of them.
    //! The records with a time the summary skips after the last run are an empty run at the
    //! end (RecordRun.outsideBefore)
    //! @param mergeGap - runs this many records apart or closer are one: the records between
    //!   them are scanned, not skipped (a short run alone would be a block of a scan alone)
    RecordRun[] crossing(long from, long to, size_t mergeGap = scanBlockLength) const pure nothrow
    {
        const n = _records.length;
        if (!summarized)
            return n == 0 ? null : [RecordRun(0, n)];
        RecordRun[] runs;
        void add(RecordRun run)
        {
            if (runs.length && run.begin - runs[$ - 1].end <= mergeGap)
                runs[$ - 1].end = run.end; // the records between are scanned: none is skipped
            else
                runs ~= run;
        }

        size_t skipped;
        foreach (run; _blocks.crossing(from, to, skipped))
            add(run);
        const tail = tailStart;
        if (tail < n)
            add(RecordRun(tail, n, skipped));
        else if (skipped != 0)
            runs ~= RecordRun(n, n, skipped);
        return runs;
    }

    //! The first record after the blocks of the summary
    private size_t tailStart() const pure nothrow @nogc
    {
        return _blocks.length * _blocks.blockLength;
    }
}

//! The most records after the blocks of a summary a search reads by their time alone: past
//! them it takes a sample and decodes (the summary lags behind: a pass builds it later).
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
    //! `summary` false
    private Records recordsOf(const(long)[] times, bool summary = true)
    {
        import formats.can.candump : CandumpFormat;
        import std.format : format;

        string text;
        foreach (t; times)
            text ~= t == none ? "no time\n" : format!"(%s.000000) can0 123#00\n"(t);
        // A summary of no block at all is of no use from the first one
        auto store = storeOf(new TestSource(text), new CandumpFormat(), TimeSummaryOptions(2, summary ? size_t.max : 0));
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
}

@("TimeSearch.inOrder: by the summary exactly, its blocks and the records after them")
unittest
{
    assert(searchOf([1, 2, none, 3, 3, 5, 6]).summarized);
    assert(searchOf([1, 2, none, 3, 3, 5, 6]).inOrder(2, () {}));
    assert(!searchOf([1, 2, 4, 3, 5, 6, 7]).inOrder(2, () {}), "within a block: a sample of 2 would miss it");
    assert(!searchOf([1, 2, 3, 4, 5, 6, 4]).inOrder(2, () {}), "at the seam with the records after the blocks");
    assert(!searchOf([1, 2, 3, 4, 5, 7, 6]).inOrder(2, () {}), "after the blocks");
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

@("TimeSearch.crossing: the runs of the blocks that may hold the span and the records after them")
unittest
{
    const search = searchOf([1, 9, 3, 4, none, none, 20, 21, 5, none, 30, 2, 40, 41, 3]);
    assert(search.crossing(4 * second, 6 * second, 0) == [RecordRun(0, 4, 0), RecordRun(8, 12, 2),
        RecordRun(14, 15, 2)], "the records after the blocks are a run of their own");
    const ended = searchOf([1, 9, 20, 21, 5]);
    assert(ended.crossing(4 * second, 6 * second, 0) == [RecordRun(0, 2, 0), RecordRun(4, 5, 2)]);
    const joined = searchOf([1, 9, 3, 4, 5]);
    assert(joined.crossing(4 * second, 6 * second, 0) == [RecordRun(0, 5, 0)], "a run goes on with them");
    const all = searchOf([1, 2, 3, 4]);
    assert(all.crossing(10 * second, 20 * second, 0) == [RecordRun(4, 4, 4)],
        "the records with a time skipped after the last run: an empty run at the end");
    const last = searchOf([1, 9, 20, 21]);
    assert(last.crossing(4 * second, 6 * second, 0) == [RecordRun(0, 2, 0), RecordRun(4, 4, 2)]);
}

@("TimeSearch.crossing: runs closer than mergeGap records are one, the records between scanned")
unittest
{
    const search = searchOf([1, 9, 3, 4, none, none, 20, 21, 5, none, 30, 2, 40, 41, 3]);
    assert(search.crossing(4 * second, 6 * second, 4) == [RecordRun(0, 15, 0)],
        "the gaps of 4 and 2 records are scanned: their records counted there, not skipped");
    assert(search.crossing(4 * second, 6 * second, 3) == [RecordRun(0, 4, 0), RecordRun(8, 15, 2)]);
    assert(search.crossing(4 * second, 6 * second) == [RecordRun(0, 15, 0)], "a block of a scan by default");
}

@("TimeSearch.crossing: without the summary, all of the records")
unittest
{
    const search = searchOf([1, 9, 3, 4, 20], false);
    assert(search.crossing(4 * second, 6 * second) == [RecordRun(0, 5, 0)]);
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
