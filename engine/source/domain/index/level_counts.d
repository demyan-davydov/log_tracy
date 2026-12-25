//! LevelCounts: how many records of a log have each level (LogLevel), counted by the passes of LogIndex as they are
//! asked for: the records covered so far, and what the ring of a stream let go taken out again. LevelTally: the
//! records of a range by their level.
//!
//! Not thread-safe: the worker of a pass adds to it under the mutex of the index, the UI thread reads it so.
module domain.index.level_counts;

import log_core.log_level : LogLevel;

//! The records of a range by their level: LogLevel.None, those with none
struct LevelTally
{
    //! One count per LogLevel, by its value
    ulong[LogLevel.max + 1] byLevel;

    //! A value past the levels (of a format that reads it from the bytes) counts as none
    void add(LogLevel level) pure nothrow @nogc @safe
    {
        ++byLevel[level <= LogLevel.max ? level : LogLevel.None];
    }

    //! Adds the records of another range
    void add(in LevelTally other) pure nothrow @nogc @safe
    {
        byLevel[] += other.byLevel[];
    }

    private void remove(in LevelTally other) pure nothrow @nogc @safe
    {
        byLevel[] -= other.byLevel[];
    }
}

struct LevelCounts
{
    //! The records a span keeps its own tally of, at least (one `add` is never split): the ring of a stream lets them go
    //! together
    enum size_t spanLength = 4096;

    // The records [from, end)
    private struct Span
    {
        size_t from, end;
        LevelTally tally;
    }

    private Span[] _spans; // in the order of the records, those left
    private LevelTally _total; // of _spans
    private size_t _covered;

    //! @returns the records before it are counted: the next ones to add start there
    size_t covered() const pure nothrow @nogc @safe
    {
        return _covered;
    }

    //! @returns the records counted and not let go, by level. After a trim it may still have some of those gone: a
    //!   span goes once all of its records did
    LevelTally total() const pure nothrow @nogc @safe
    {
        return _total;
    }

    //! The records [covered, end) are counted: `tally`
    void add(size_t end, in LevelTally tally) pure nothrow @safe
    {
        assert(end >= _covered);
        // A growing log is counted a few records at a time: they join the last span till it is long enough
        if (_spans.length == 0 || _spans[$ - 1].end - _spans[$ - 1].from >= spanLength)
            _spans ~= Span(_covered);
        _spans[$ - 1].tally.add(tally);
        _spans[$ - 1].end = end;
        _total.add(tally);
        _covered = end;
    }

    //! The records before `first` are gone
    void dropBefore(size_t first) pure nothrow @nogc @safe
    {
        while (_spans.length && _spans[0].end <= first)
        {
            _total.remove(_spans[0].tally);
            _spans = _spans[1 .. $];
        }
        if (_covered < first)
            _covered = first;
    }

    //! Counted anew from `first`, the first record left: the levels of the records are others
    void restart(size_t first) pure nothrow @nogc @safe
    {
        _spans = null;
        _total = LevelTally.init;
        _covered = first;
    }
}

version (unittest)
{
    //! `errors` records of Error and `infos` of Info
    private LevelTally tallyOf(size_t errors, size_t infos)
    {
        LevelTally tally;
        tally.byLevel[LogLevel.Error] = errors;
        tally.byLevel[LogLevel.Info] = infos;
        return tally;
    }
}

@("LevelTally.add: a record by its level, one of no known level as with none")
unittest
{
    LevelTally tally;
    tally.add(LogLevel.Warn);
    tally.add(LogLevel.Warn);
    tally.add(LogLevel.None);
    tally.add(cast(LogLevel) 200);
    assert(tally.byLevel[LogLevel.Warn] == 2 && tally.byLevel[LogLevel.None] == 2);
}

@("LevelCounts: ranges added one after another, however short, make the total")
unittest
{
    LevelCounts counts;
    counts.add(3, tallyOf(1, 2));
    counts.add(3 + LevelCounts.spanLength, tallyOf(LevelCounts.spanLength, 0));
    counts.add(5 + LevelCounts.spanLength, tallyOf(0, 2));
    assert(counts.covered == 5 + LevelCounts.spanLength);
    assert(counts.total == tallyOf(1 + LevelCounts.spanLength, 4));
}

@("LevelCounts.dropBefore: the spans gone whole are taken out, one gone in part stays")
unittest
{
    enum span = LevelCounts.spanLength;
    LevelCounts counts;
    counts.add(span, tallyOf(span, 0));
    counts.add(2 * span, tallyOf(0, span));
    counts.add(2 * span + 1, tallyOf(1, 0));
    counts.dropBefore(span - 1);
    assert(counts.total == tallyOf(span + 1, span), "a record of the first span is left");
    counts.dropBefore(span);
    assert(counts.total == tallyOf(1, span));
    counts.dropBefore(2 * span);
    assert(counts.total == tallyOf(1, 0) && counts.covered == 2 * span + 1);
}

@("LevelCounts.dropBefore: records gone before they were counted are not waited for")
unittest
{
    LevelCounts counts;
    counts.add(10, tallyOf(10, 0));
    counts.dropBefore(25);
    assert(counts.covered == 25 && counts.total == LevelTally.init);
    counts.add(27, tallyOf(0, 2));
    assert(counts.total == tallyOf(0, 2));
}

@("LevelCounts.restart: nothing is counted from the first record left on")
unittest
{
    LevelCounts counts;
    counts.add(10, tallyOf(4, 6));
    counts.restart(3);
    assert(counts.covered == 3 && counts.total == LevelTally.init);
}
