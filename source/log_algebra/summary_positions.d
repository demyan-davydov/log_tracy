//! The positions of a record set an exact read by time still reads once the whole blocks of the
//! time summary within its runs are taken from the summary (domain/index/time_summary.BlockSpan):
//! the positions around those blocks, as segments of the set's positions in a row, its numbers
//! not copied. What LeasedLog.timeExtent folds.
module log_algebra.summary_positions;

import domain.index.time_summary : BlockSpan, TimeBlocks;
import log_algebra.numbers : RecordNumbers;

//! @brief The positions of a set left to read when the whole blocks of a time summary within its
//! runs are taken from the summary: numbered from 0 (length()), each the position of the set at()
//! gives. Immutable
struct PositionsLeft
{
    // The positions left from `start` on are those of the set from `at` on, to the next segment
    private static struct Segment
    {
        size_t start;
        size_t at;
    }

    private immutable(Segment)[] _segments; // none: every position of the set is left
    private size_t _length;

    //! @returns the positions of `numbers` left once the whole blocks of `blocks` within its runs are
    //!   taken: each such span of blocks given to `summarized`, in order. Numbers written out, or no
    //!   summary: every position. Costs a step a run, and a segment a run with whole blocks
    static PositionsLeft of(const RecordNumbers numbers, const TimeBlocks blocks,
        scope void delegate(BlockSpan span) summarized)
    {
        PositionsLeft left;
        left._length = numbers.length;
        if (!numbers.byRuns || !blocks.exists)
            return left;
        Segment[] segments;
        size_t position; // of the first record of the run in the set
        size_t kept; // positions left before the segment open now
        size_t keptFrom; // the position of the set the segment open now begins at
        foreach (run; numbers.runs)
        {
            if (run.length >= blocks.blockLength) // a shorter one holds no whole block
            {
                const span = blocks.wholeBlocks(run.first, ulong(run.last) + 1);
                if (!span.empty)
                {
                    summarized(span);
                    const skipFrom = position + (span.recordsFrom - run.first);
                    segments ~= Segment(kept, keptFrom);
                    kept += skipFrom - keptFrom;
                    keptFrom = position + (span.recordsTo - run.first);
                }
            }
            position += run.length;
        }
        if (segments.length == 0)
            return left;
        segments ~= Segment(kept, keptFrom);
        left._segments = cast(immutable) segments;
        left._length = kept + position - keptFrom;
        return left;
    }

    //! @returns how many positions are left
    size_t length() const pure nothrow @nogc
    {
        return _length;
    }

    //! @returns the position of the set the position `k` < length() left is: by a binary search
    //!   over the segments, few
    size_t at(size_t k) const pure nothrow @nogc
    {
        assert(k < _length);
        if (_segments.length == 0)
            return k;
        size_t low = 0, high = _segments.length; // the first segment starting past k
        while (low < high)
        {
            const middle = low + (high - low) / 2;
            if (_segments[middle].start <= k)
                low = middle + 1;
            else
                high = middle;
        }
        const segment = _segments[low - 1];
        return segment.at + (k - segment.start);
    }
}

version (unittest)
{
    import domain.index.time_summary : TimeBlock, TimeSummary, TimeSummaryOptions;
    import log_algebra.numbers : Run;

    // The positions left of `numbers` by a summary of `blocks` blocks of 2 records, and the spans taken
    private PositionsLeft leftOf(const RecordNumbers numbers, size_t blocks, out BlockSpan[] taken)
    {
        auto summary = TimeSummary(0, TimeSummaryOptions(2));
        foreach (i; 0 .. blocks)
            summary.append(TimeBlock.init);
        BlockSpan[] spans;
        const left = PositionsLeft.of(numbers, summary.blocks(blocks * 2), (BlockSpan span) { spans ~= span; });
        taken = spans;
        return left;
    }

    // The positions of the set `left` keeps, in order
    private size_t[] positions(const PositionsLeft left)
    {
        size_t[] all;
        foreach (k; 0 .. left.length)
            all ~= left.at(k);
        return all;
    }
}

@("PositionsLeft: the positions of the runs around the whole blocks of the summary, the blocks given")
unittest
{
    BlockSpan[] taken;
    // Records 1..6 (positions 0..5) and 9..12 (positions 6..9), blocks of 2: [2, 6) and [10, 12) whole
    const left = leftOf(RecordNumbers.ofRuns([Run(1, 6), Run(9, 12)]), 8, taken);
    assert(taken.length == 2 && taken[0].first == 1 && taken[0].end == 3 && taken[1].first == 5 && taken[1].end == 6);
    assert(positions(left) == [0, 5, 6, 9], "records 1, 6, 9 and 12");
}

@("PositionsLeft: every position when no run holds a whole block, the numbers are written out or there is no summary")
unittest
{
    BlockSpan[] taken;
    assert(positions(leftOf(RecordNumbers.ofRuns([Run(1, 2), Run(5, 5)]), 4, taken)) == [0, 1, 2] && taken.length == 0,
        "runs that cut blocks");
    assert(positions(leftOf(RecordNumbers.of([0, 1, 2, 3]), 2, taken)) == [0, 1, 2, 3] && taken.length == 0,
        "written out");
    const all = RecordNumbers.ofRuns([Run(0, 3)]);
    assert(PositionsLeft.of(all, TimeBlocks.init, (BlockSpan) { assert(false); }).length == 4, "no summary");
}

@("PositionsLeft: a run all of whole blocks leaves none of its positions; the summary covers only some blocks")
unittest
{
    BlockSpan[] taken;
    assert(leftOf(RecordNumbers.ofRuns([Run(0, 3)]), 2, taken).length == 0 && taken.length == 1);
    assert(positions(leftOf(RecordNumbers.ofRuns([Run(0, 5)]), 1, taken)) == [2, 3, 4, 5],
        "past the blocks the summary has");
    assert(positions(leftOf(RecordNumbers.ofRuns([Run(0, 1), Run(3, 3), Run(4, 5)]), 3, taken)) == [2],
        "adjacent runs, each of a whole block");
}
