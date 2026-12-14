//! The blocks of a log paired from its records marked as openings and closings (pairBlocks),
//! the second stage of `blocks` (log_algebra/span_operations), pure: by their key, by a stack
//! (a closing closes the last opening of its key: nested calls), an anomaly of the log a status
//! of its span, never an error (unclosed, a closing without an opening, over a limit).
module log_algebra.blocks;

import domain.document_id : DocumentId;
import log_algebra.log_source : MarkedRecord;
import log_algebra.spans : Span;

//! How records marked pair into blocks
struct BlockRules
{
    uint opening; //!< the bit of MarkedRecord.matched of an opening
    uint closing; //!< of a closing
    long maxSpan = long.max; //!< ns: a closed block longer than it is over the limit
}

//! @returns the blocks of the log `log` of the records `rows` (in the order of their numbers;
//!   their keys numbers: LogSource.mark) by `rules`: closed (or over the limit), unclosed up to
//!   `lastRecord` (the last record of the base; the time of its end noTime, read by the
//!   caller), closings alone; in any order.
//!   The time of a span is the least and the most of the times of its first and last records
//!   (a clock may go back), in the log's own time; noTime for one without a time
Span[] pairBlocks(DocumentId log, const(MarkedRecord)[] rows, BlockRules rules, uint lastRecord) pure
{
    import log_algebra.clock : minus;
    import log_algebra.spans : noTime, SpanStatus;

    Span spanOf(in MarkedRecord first, uint last, SpanStatus status, uint depth)
    {
        Span span;
        span.log = log;
        span.first = first.record;
        span.length = size_t(last) - first.record + 1; // in size_t: of [0, uint.max] too
        span.time.start = first.timed ? first.ns : noTime;
        span.block.status = status;
        span.block.depth = depth;
        return span;
    }

    // The openings not closed yet of a key, the last on top: the array never shrinks, so an
    // opening after a closing writes in place (a slice cut would copy the whole stack)
    struct Stack
    {
        MarkedRecord[] items;
        size_t top;
    }

    Stack[] open; // by the number of a key: grown as keys come
    Span[] spans;
    foreach (ref row; rows)
    {
        const opens = (row.matched & rules.opening) != 0 && row.openKeyed;
        const closes = (row.matched & rules.closing) != 0 && row.closeKeyed;
        auto stack = closes && row.closeKey < open.length ? &open[row.closeKey] : null;
        if (stack !is null && stack.top)
        {
            const opening = stack.items[--stack.top];
            auto span = spanOf(opening, row.record, SpanStatus.closed, cast(uint) stack.top);
            span.time.end = row.timed ? row.ns : noTime;
            if (opening.timed && row.timed)
            {
                // A clock gone back: the block spans the least and the most of the two times
                if (span.time.end < span.time.start)
                {
                    span.time.end = span.time.start;
                    span.time.start = row.ns;
                }
                if (minus(span.time.end, span.time.start) > rules.maxSpan)
                    span.block.status = SpanStatus.overLimit;
            }
            spans ~= span;
        }
        else if (opens)
        {
            if (row.openKey >= open.length)
                open.length = row.openKey + 1;
            auto pushed = &open[row.openKey];
            if (pushed.top == pushed.items.length)
                pushed.items ~= row;
            else
                pushed.items[pushed.top] = row;
            ++pushed.top;
        }
        else if (closes)
        {
            auto span = spanOf(row, row.record, SpanStatus.orphanClose, 0);
            span.time.end = span.time.start;
            spans ~= span;
        }
    }
    foreach (ref stack; open)
        foreach (depth, ref opening; stack.items[0 .. stack.top])
            spans ~= spanOf(opening, lastRecord, SpanStatus.unclosed, cast(uint) depth);
    return spans;
}

version (unittest)
{
    import log_algebra.spans : Block, noTime, SpanStatus, SpanTime;
    import utils.interval_set : Interval;

    private enum uint open = 1, close = 2;

    // A record marked: `roles` the bits of open and close, its key (both roles), its time or noTime
    private MarkedRecord row(uint record, uint roles, long ns = noTime, uint key = 0, bool keyed = true)
    {
        MarkedRecord r;
        r.record = record;
        r.matched = roles;
        r.openKeyed = r.closeKeyed = keyed;
        r.openKey = r.closeKey = key;
        r.timed = ns != noTime;
        r.ns = ns;
        return r;
    }

    private Span[] paired(const(MarkedRecord)[] rows, uint lastRecord = 99, long maxSpan = long.max)
    {
        import std.algorithm.sorting : sort;

        auto spans = pairBlocks(DocumentId(1), rows, BlockRules(open, close, maxSpan), lastRecord);
        spans.sort!((a, b) => a.first < b.first);
        return spans;
    }
}

@("pairBlocks: a closing closes the last opening: nested blocks, their depth")
unittest
{
    const spans = paired([row(1, open, 10), row(2, open, 20), row(3, close, 30), row(5, close, 50)]);
    assert(spans.length == 2);
    assert(spans[0].records == Interval(1, 5) && spans[0].block == Block(SpanStatus.closed, 0));
    assert(spans[0].time.start == 10 && spans[0].time.end == 50);
    assert(spans[1].records == Interval(2, 3) && spans[1].block.depth == 1);
}

@("pairBlocks: an opening never closed lasts to the last record of the base; a closing without an opening alone")
unittest
{
    const spans = paired([row(1, close, 10), row(2, open, 20), row(4, open, 40), row(5, close, 50)], 9);
    assert(spans.length == 3);
    assert(spans[0].records == Interval(1, 1) && spans[0].block.status == SpanStatus.orphanClose
        && spans[0].time == SpanTime(10, 10));
    assert(spans[1].records == Interval(2, 9) && spans[1].block.status == SpanStatus.unclosed
        && spans[1].time == SpanTime(20, noTime), "the time of its last record read later");
    assert(spans[2].records == Interval(4, 5) && spans[2].block == Block(SpanStatus.closed, 1));
}

@("pairBlocks: by key, a closing closes the last opening of its own key")
unittest
{
    const spans = paired([row(1, open, 10, 7), row(2, open, 20, 8), row(3, close, 30, 7), row(4, close, 40, 8)]);
    assert(spans.length == 2);
    assert(spans[0].records == Interval(1, 3) && spans[0].block.depth == 0);
    assert(spans[1].records == Interval(2, 4) && spans[1].block.depth == 0, "a depth by its key");
}

@("pairBlocks: a record both opening and closing closes a block of its key if one is open, else opens one")
unittest
{
    const spans = paired([row(1, open | close, 10), row(2, open | close, 20), row(3, open | close, 30)]);
    assert(spans.length == 2);
    assert(spans[0].records == Interval(1, 2) && spans[0].block.status == SpanStatus.closed);
    assert(spans[1].records == Interval(3, 99) && spans[1].block.status == SpanStatus.unclosed);
}

@("pairBlocks: a record of no key in its role is passed")
unittest
{
    const spans = paired([row(1, open, 10, 0, false), row(2, close, 20, 0, false), row(3, open, 30), row(4, close, 40)]);
    assert(spans.length == 1 && spans[0].records == Interval(3, 4));
}

@("pairBlocks: a closed block longer than maxSpan is over the limit; one of no time is not judged")
unittest
{
    const spans = paired([row(1, open, 10), row(2, close, 30), row(3, open, 40), row(4, close, 45), row(5, open),
        row(6, close)], 99, 10);
    assert(spans[0].block.status == SpanStatus.overLimit && spans[1].block.status == SpanStatus.closed);
    assert(spans[2].block.status == SpanStatus.closed && spans[2].time.start == noTime);
}

@("pairBlocks: a closing earlier in time than its opening: the block spans the least and the most of their times")
unittest
{
    const spans = paired([row(1, open, 50), row(2, close, 30)]);
    assert(spans.length == 1 && spans[0].time.start == 30 && spans[0].time.end == 50);
}

@("pairBlocks: a long stack of openings closed and opened again keeps every block")
unittest
{
    MarkedRecord[] rows;
    uint record;
    foreach (_; 0 .. 2000)
        rows ~= row(record++, open);
    foreach (_; 0 .. 500)
    {
        rows ~= row(record++, close);
        rows ~= row(record++, open);
    }
    const spans = paired(rows, record);
    size_t closed, unclosed;
    foreach (ref span; spans)
        (span.block.status == SpanStatus.closed ? closed : unclosed)++;
    assert(closed == 500 && unclosed == 2000);
}

@("pairBlocks: a block across the whole axis is over any limit, not wrapped")
unittest
{
    const spans = paired([row(1, open, long.min + 1), row(2, close, long.max)], 99, 10);
    assert(spans[0].block.status == SpanStatus.overLimit);
}

