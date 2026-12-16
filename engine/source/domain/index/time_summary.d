//! The time summary of a log: the times of its records by blocks of records in a row (the
//! least and the most, the first and the last, how many have one, whether they never go
//! back), the blocks built by a stage of the index as the records load (LogIndex.runPass, domain/index/time_scan), for
//! the time search to skip whole blocks (domain/time_search) and the least and the most time of
//! a record set to take them from the summary (BlockSpan: the whole blocks among some records).
module domain.index.time_summary;

import utils.chunked_array : ChunkedArray;

//! What the summary knows of a block of records: of its records with a time, the others
//! left out
struct TimeBlock
{
    long min = long.max; //!< the least time
    long max = long.min; //!< the most
    long first; //!< the time of the first record with one: the order at the seam with the block before
    long last; //!< of the last one: the order at the seam with the block after
    uint timed; //!< records with a time; 0: the other fields mean nothing
    bool ordered = true; //!< their times never decrease within the block

    //! @brief Adds the time of the next record of the block that has one, in the order of
    //! their numbers
    void add(long ns) pure nothrow @nogc @safe
    {
        if (timed == 0)
            first = ns;
        else if (ns < last)
            ordered = false;
        last = ns;
        if (ns < min)
            min = ns;
        if (ns > max)
            max = ns;
        ++timed;
    }

    //! @returns true if a record of the block may have a time in [from, to]
    bool crosses(long from, long to) const pure nothrow @nogc @safe
    {
        return timed != 0 && min <= to && max >= from;
    }
}

//! @brief The full blocks of a summary a reader of some records reads (TimeSummary.blocks), or
//! none (TimeBlocks.init: the records have no summary). Read from any thread, as the records
struct TimeBlocks
{
    private const(TimeSummary)* _summary; // null: none
    private size_t _length;

    //! @returns true if the records have a summary, whether of any block or none yet
    bool exists() const pure nothrow @nogc @safe
    {
        return _summary !is null;
    }

    //! The blocks
    size_t length() const pure nothrow @nogc @safe
    {
        return _length;
    }

    //! Records in a block
    size_t blockLength() const pure nothrow @nogc
    {
        return _summary.blockLength;
    }

    //! The index of the column of the times among the columns of the log
    size_t column() const pure nothrow @nogc
    {
        return _summary.column;
    }

    TimeBlock opIndex(size_t i) const pure nothrow @nogc
    {
        assert(i < _length);
        return (*_summary)[i];
    }

    //! @returns the blocks of this view (length() of them, not every block of the summary) whose
    //!   records are all among the records [from, to); an empty span if none is
    BlockSpan wholeBlocks(size_t from, size_t to) const pure nothrow @nogc
    {
        if (_summary is null || from >= to)
            return BlockSpan.init;
        const length = _summary.blockLength;
        const first = (from + length - 1) / length;
        const end = to / length < _length ? to / length : _length;
        return first < end ? BlockSpan(first, end, length) : BlockSpan.init;
    }

    //! TimeSummary.ordered of the blocks
    bool ordered() const pure nothrow @nogc
    {
        return _summary is null || _summary.ordered(_length);
    }

    //! @brief The time of the last record with one among the records of the blocks (the `last` of the
    //! last block with a time)
    //! @returns false if none of them has a time (or there is no block)
    bool lastTime(out long time) const pure nothrow @nogc
    {
        foreach_reverse (i; 0 .. _length)
        {
            const b = (*_summary)[i];
            if (b.timed != 0)
            {
                time = b.last;
                return true;
            }
        }
        return false;
    }

    //! TimeSummary.firstReaching of the blocks
    size_t firstReaching(long t, bool after) const pure nothrow @nogc
    {
        return _summary is null ? 0 : _summary.firstReaching(_length, t, after);
    }

    //! @brief The least and the most time of the records of the blocks
    //! @returns false if none of them has a time (or there is no block)
    bool extent(out long min, out long max) const pure nothrow @nogc
    {
        return extent(0, _length, min, max);
    }

    //! @brief The least and the most time of the records of the blocks of `span`, blocks of this
    //! view (wholeBlocks gives them)
    //! @returns false if none of them has a time (or the span is empty)
    bool extent(BlockSpan span, out long min, out long max) const pure nothrow @nogc
    {
        return extent(span.first, span.end, min, max);
    }

    // The least and the most time of the records of the blocks [first, end), end <= length()
    private bool extent(size_t first, size_t end, out long min, out long max) const pure nothrow @nogc
    {
        assert(first <= end && end <= _length);
        bool any;
        min = long.max;
        max = long.min;
        foreach (i; first .. end)
        {
            const b = (*_summary)[i];
            if (b.timed == 0)
                continue;
            any = true;
            if (b.min < min)
                min = b.min;
            if (b.max > max)
                max = b.max;
        }
        return any;
    }
}

//! Blocks of a summary in a row (TimeBlocks.wholeBlocks): [first, end), none if empty, and the records they hold
struct BlockSpan
{
    size_t first; //!< the first block
    size_t end; //!< the block after the last; == first: none
    size_t blockLength; //!< records in a block

    //! @returns true if it has no block
    bool empty() const pure nothrow @nogc @safe
    {
        return first == end;
    }

    //! @returns the first record of its blocks
    size_t recordsFrom() const pure nothrow @nogc @safe
    {
        return first * blockLength;
    }

    //! @returns the record after the last one of its blocks
    size_t recordsTo() const pure nothrow @nogc @safe
    {
        return end * blockLength;
    }
}

//! How a summary is built
struct TimeSummaryOptions
{
    size_t blockLength = 4096; //!< records in a block: a trial value, the measurement decides
    size_t maxBlocks = size_t.max; //!< blocks it keeps at most: one more makes it of no use
}

//! @brief The times of the records of a log by blocks of blockLength records in a row, the
//! first records of the log: full blocks only, appended in order. A reader reads the blocks
//! it took the count of under the lock of their holder (blocks()), the writer appending
//! after them under that lock (ChunkedArray: the blocks never move), as OffsetIndex is read.
//! The times are those of one column of the log (column()); TimeSummary.init is no summary.
struct TimeSummary
{
    private ChunkedArray!(TimeBlock, 10) _blocks;
    private TimeSummaryOptions _options;
    private ptrdiff_t _column = -1; // -1: no summary
    private bool _failed; // a block could not be kept: of no use from then on
    private size_t _backAt = size_t.max; // the first block whose times go back (within it or at its seam), max if none
    private bool _anyTime; // a block appended had a time
    private long _lastTime; // the `last` of the last block appended with a time

    @disable this(this); // owns its memory

    //! @param column - the index of the column of the times among the columns of the log
    this(size_t column, TimeSummaryOptions options = TimeSummaryOptions.init) pure nothrow @nogc @safe
    {
        assert(options.blockLength > 0);
        _column = column;
        _options = options;
    }

    //! @returns true if it summarizes the records added: built for a column, never failed
    bool usable() const pure nothrow @nogc @safe
    {
        return _column >= 0 && !_failed;
    }

    //! The index of the column of the times among the columns of the log
    size_t column() const pure nothrow @nogc @safe
    {
        assert(_column >= 0);
        return _column;
    }

    size_t blockLength() const pure nothrow @nogc @safe
    {
        return _options.blockLength;
    }

    //! @returns the records its blocks cover: the first ones of the log
    size_t records() const pure nothrow @nogc
    {
        return _blocks.length * _options.blockLength;
    }

    //! @returns true if it is usable and doesn't cover all the full blocks of `records` records
    bool behind(size_t records) const pure nothrow @nogc
    {
        return usable && _blocks.length < records / _options.blockLength;
    }

    //! @brief Appends the block of the next blockLength records
    //! @returns false if the summary is not usable(), or if the block can't be kept (out of
    //!   memory, maxBlocks): the summary is of no use from then on (usable() false)
    bool append(TimeBlock block) nothrow @nogc
    {
        if (!usable)
            return false;
        const at = _blocks.length;
        _failed = _blocks.length == _options.maxBlocks || !_blocks.append(block);
        if (_failed)
            return false;
        if (block.timed != 0)
        {
            if (_backAt == size_t.max && (!block.ordered || (_anyTime && block.first < _lastTime)))
                _backAt = at;
            _anyTime = true;
            _lastTime = block.last;
        }
        return true;
    }

    //! @returns the blocks a reader of the first `records` records reads: those of them built
    //!   (with the lock their writer appends under)
    size_t blockCount(size_t records) const pure nothrow @nogc
    {
        const full = records / _options.blockLength;
        return full < _blocks.length ? full : _blocks.length;
    }

    //! @returns the blocks a reader of the first `records` records reads (blockCount), none if
    //!   the summary is not usable(): kept in place while they are read (a field of the holder).
    //!   With the lock their writer appends under
    TimeBlocks blocks(size_t records) const pure nothrow @nogc return
    {
        return usable ? TimeBlocks(&this, blockCount(records)) : TimeBlocks.init;
    }

    //! @returns the block `i` < blockCount
    TimeBlock opIndex(size_t i) const pure nothrow @nogc
    {
        return _blocks[i];
    }

    //! @returns true if the times of the records of blocks [0, blocks) never decrease: within
    //!   each and at the seams (a block of no time leaves the seam to the next one). O(1): the first
    //!   block going back is kept as they are appended
    bool ordered(size_t blocks) const pure nothrow @nogc
    {
        return blocks <= _backAt;
    }

    //! @returns the first of blocks [0, blocks) whose records reach `t` (a time not before it,
    //!   or after it with `after`), by binary search: the blocks are ordered; `blocks` if none
    size_t firstReaching(size_t blocks, long t, bool after) const pure nothrow @nogc
    {
        // Whether the last block with a time up to `i` reaches t: false, then true
        bool reached(size_t i)
        {
            for (size_t j = i + 1; j-- > 0;)
            {
                const b = _blocks[j];
                if (b.timed != 0)
                    return after ? b.max > t : b.max >= t;
            }
            return false;
        }

        size_t low = 0, high = blocks;
        while (low < high)
        {
            const middle = low + (high - low) / 2;
            if (reached(middle))
                high = middle;
            else
                low = middle + 1;
        }
        return low;
    }

    //! Forgets every block: usable again if it was built for a column
    void clear() nothrow @nogc
    {
        _blocks.clear();
        _failed = false;
    }
}

version (unittest)
{
    enum long none = long.min; // no time, in the lists of the tests

    //! A summary of blocks of `blockLength` records, of the column 0
    private TimeSummary summaryOf(size_t blockLength, size_t maxBlocks = size_t.max)
    {
        return TimeSummary(0, TimeSummaryOptions(blockLength, maxBlocks));
    }

    //! @returns the block of the records of `times`
    private TimeBlock blockOf(const(long)[] times)
    {
        TimeBlock block;
        foreach (t; times)
            if (t != none)
                block.add(t);
        return block;
    }

    //! Appends the blocks of `times`, blockLength records each: a whole number of them
    private void fill(ref TimeSummary summary, const(long)[] times)
    {
        const length = summary.blockLength;
        assert(times.length % length == 0);
        for (size_t i = 0; i < times.length; i += length)
            assert(summary.append(blockOf(times[i .. i + length])));
    }
}

@("TimeBlock.add: the least, most, first and last time of a block, how many, in order or not")
unittest
{
    const b = blockOf([5, 3, none, 9, 7]);
    assert(b.min == 3 && b.max == 9 && b.first == 5 && b.last == 7 && b.timed == 4 && !b.ordered);
    const sorted = blockOf([none, 1, 1, 4]);
    assert(sorted.ordered && sorted.first == 1 && sorted.last == 4 && sorted.timed == 3);
    assert(TimeBlock.init.ordered && TimeBlock.init.timed == 0);
}

@("TimeSummary: the blocks a reader of some records reads, those of them built")
unittest
{
    auto summary = summaryOf(4);
    fill(summary, [5, 3, 9, 7]);
    assert(summary.records == 4);
    assert(summary.blockCount(6) == 1 && summary.blockCount(3) == 0, "full blocks only");
    assert(summary.blockCount(100) == 1, "only the blocks built");
    assert(summary.behind(8) && !summary.behind(7), "a full block of 8 records is not built yet");
    fill(summary, [10, 11, 12, 13]);
    assert(summary.blockCount(8) == 2 && summary[1].ordered && summary[1].first == 10 && summary[1].last == 13);
    assert(!TimeSummary.init.behind(100), "no summary is never behind");
}

@("TimeSummary: records without a time are left out of a block")
unittest
{
    auto summary = summaryOf(4);
    fill(summary, [none, 8, none, 6, none, none, none, none]);
    const b = summary[0];
    assert(b.timed == 2 && b.min == 6 && b.max == 8 && b.first == 8 && b.last == 6 && !b.ordered);
    assert(summary[1].timed == 0 && summary[1].ordered);
    assert(!summary[1].crosses(long.min, long.max), "a block of no time crosses nothing");
}

@("TimeSummary.ordered: within each block and at the seams, a block of no time skipped")
unittest
{
    auto summary = summaryOf(2);
    fill(summary, [1, 2, 2, 3, none, none, 3, 4]);
    assert(summary.ordered(4));
    fill(summary, [6, 5]);
    assert(summary.ordered(4) && !summary.ordered(5), "only the blocks asked");

    auto seam = summaryOf(2);
    fill(seam, [1, 5, none, none, 4, 6]);
    assert(seam.ordered(2) && !seam.ordered(3), "5, then 4 after a block of no time");
}

@("TimeSummary.firstReaching: the first block reaching a time, by binary search over ordered blocks")
unittest
{
    auto summary = summaryOf(2);
    fill(summary, [1, 2, 3, 4, none, none, 4, 6, 8, 9]);
    assert(summary.firstReaching(5, 0, false) == 0);
    assert(summary.firstReaching(5, 2, false) == 0);
    assert(summary.firstReaching(5, 2, true) == 1);
    assert(summary.firstReaching(5, 4, false) == 1, "the first block of a time equal to it");
    assert(summary.firstReaching(5, 4, true) == 3, "a block of no time is skipped");
    assert(summary.firstReaching(5, 9, false) == 4);
    assert(summary.firstReaching(5, 9, true) == 5, "none");
    assert(summary.firstReaching(3, 7, false) == 3, "none among the blocks asked");
    assert(summary.firstReaching(0, 0, false) == 0);
}

@("TimeSummary.usable: built for a column, until a block can't be kept")
unittest
{
    TimeSummary none;
    assert(!none.usable, "TimeSummary.init is no summary");
    auto summary = summaryOf(2, 1);
    assert(summary.usable && summary.column == 0);
    fill(summary, [1, 2]);
    assert(!summary.append(blockOf([3, 4])), "a second block is one too many");
    assert(!summary.usable && !summary.behind(100));
    assert(summary.blockCount(2) == 1 && summary[0].last == 2, "the blocks kept stay");
    summary.clear();
    assert(summary.usable, "of use again once cleared");
}

@("TimeSummary.blocks: the full blocks below a number of records, none if not usable")
unittest
{
    auto summary = summaryOf(2, 2);
    fill(summary, [1, 2]);
    const blocks = summary.blocks(3);
    assert(blocks.exists && blocks.length == 1 && blocks[0].last == 2 && blocks.column == 0);
    assert(summary.blocks(1).exists && summary.blocks(1).length == 0, "a summary of no block yet");
    fill(summary, [3, 4]);
    assert(blocks.length == 1, "a view doesn't grow");
    assert(!summary.append(blockOf([5, 6])), "a third block is one too many");
    assert(!summary.blocks(4).exists, "none once of no use");
    assert(!TimeSummary.init.blocks(0).exists);
}

@("TimeBlocks.extent: the least and the most time of the blocks, a block of no time skipped")
unittest
{
    auto summary = summaryOf(2);
    fill(summary, [5, 3, none, none, 9, 7, 4, 8]);
    long min, max;
    assert(summary.blocks(8).extent(min, max) && min == 3 && max == 9);
    assert(summary.blocks(4).extent(min, max) && min == 3 && max == 5, "only the blocks read");
    assert(!summary.blocks(1).extent(min, max), "no full block");
    auto timeless = summaryOf(2);
    fill(timeless, [none, none]);
    assert(!timeless.blocks(2).extent(min, max), "no time");
    assert(!TimeBlocks.init.extent(min, max), "no summary");
}

@("TimeBlocks.wholeBlocks: the blocks of a view whose records are all among some records")
unittest
{
    auto summary = summaryOf(2);
    fill(summary, [1, 2, 3, 4, 5, 6]);
    const blocks = summary.blocks(6);
    bool spans(const BlockSpan span, size_t first, size_t end)
    {
        return span.first == first && span.end == end && span.recordsFrom == first * 2 && span.recordsTo == end * 2;
    }

    assert(spans(blocks.wholeBlocks(0, 6), 0, 3));
    assert(spans(blocks.wholeBlocks(1, 6), 1, 3), "a block cut at its start left out");
    assert(spans(blocks.wholeBlocks(0, 5), 0, 2), "and one cut at its end");
    assert(spans(blocks.wholeBlocks(0, 100), 0, 3), "only the blocks it has");
    assert(blocks.wholeBlocks(1, 3).empty && blocks.wholeBlocks(4, 4).empty, "none");
    assert(spans(summary.blocks(4).wholeBlocks(0, 6), 0, 2), "a view of fewer blocks");
    assert(TimeBlocks.init.wholeBlocks(0, 6).empty);
}

@("TimeBlocks.extent: of a span of the blocks, a block of no time skipped")
unittest
{
    auto summary = summaryOf(2);
    fill(summary, [5, 3, none, none, 9, 7, 4, 8]);
    const blocks = summary.blocks(8);
    long min, max;
    assert(blocks.extent(BlockSpan(1, 3, 2), min, max) && min == 7 && max == 9);
    assert(blocks.extent(BlockSpan(3, 4, 2), min, max) && min == 4 && max == 8);
    assert(!blocks.extent(BlockSpan(1, 2, 2), min, max), "a block of no time");
    assert(!blocks.extent(BlockSpan.init, min, max), "no block");
}

@("TimeSummary.clear: no record, no block")
unittest
{
    auto summary = summaryOf(2);
    fill(summary, [1, 2]);
    summary.clear();
    assert(summary.records == 0 && summary.blockCount(2) == 0);
    fill(summary, [7, 8]);
    assert(summary.blockCount(2) == 1 && summary[0].first == 7);
}

@("TimeBlocks.lastTime: the last time of the last block that has one")
unittest
{
    auto summary = summaryOf(2);
    fill(summary, [5, 3, 9, 7, none, none]);
    long time;
    assert(summary.blocks(6).lastTime(time) && time == 7, "a block of no time skipped");
    assert(summary.blocks(2).lastTime(time) && time == 3, "only the blocks read");
    assert(!summary.blocks(1).lastTime(time), "no full block");
    auto timeless = summaryOf(2);
    fill(timeless, [none, none]);
    assert(!timeless.blocks(2).lastTime(time), "no time");
    assert(!TimeBlocks.init.lastTime(time), "no summary");
}
