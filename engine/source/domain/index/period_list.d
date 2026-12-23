//! PeriodList: which period, a day or a year, each record of a log is of, kept as the records it turns at. What
//! domain/index/clock_days and calendar_years, which know when it turns, keep their count in.
module domain.index.period_list;

import utils.chunked_array : ChunkedArray, lowerBoundBy;

//! @brief The period of each record, 0 that of the first one; below 0 before it. One writer (turn) and any number of
//! readers, each by the Seen taken with its records: a turn once written stays
struct PeriodList
{
    //! The most turns kept: past any log, only times mixed up beyond the rules come here. The period stays after them
    enum size_t mostTurns = 1 << 16;

    //! What was known of the periods when it was taken: the same ones for as long as it is kept
    static struct Seen
    {
        private size_t _turns;
        private size_t _undecided = size_t.max; // the first record of a turn that may turn out none
        private int _undecidedPeriod;

        //! @returns true if every record is of the period 0
        bool none() const pure nothrow @nogc @safe
        {
            return _turns == 0 && _undecided == size_t.max;
        }

        //! @returns the first record whose period may turn out another; size_t.max: none
        size_t undecided() const pure nothrow @nogc @safe
        {
            return _undecided;
        }
    }

    private static struct Turn
    {
        size_t record; // the first of the period
        int period;
    }

    private ChunkedArray!(Turn, 10) _turns;
    private int _current;

    //! The period of the records from the last turn on
    int current() const pure nothrow @nogc @safe
    {
        return _current;
    }

    //! @brief The records from `record` on, above those of the turns before, are `by` periods later. Lost at the limit or
    //! with no memory: the period stays
    void turn(size_t record, int by) nothrow @nogc
    {
        if (by != 0 && _turns.length < mostTurns && _turns.append(Turn(record, _current + by)))
            _current += by;
    }

    //! @param undecided - the first record of a turn to the next period that isn't written yet and may turn out none
    Seen seen(size_t undecided = size_t.max) const pure nothrow @nogc
    {
        if (undecided == size_t.max || _turns.length >= mostTurns)
            return Seen(_turns.length);
        return Seen(_turns.length, undecided, _current + 1);
    }

    //! @returns the period of the record as `seen` knows it
    int periodOf(size_t record, Seen seen) const pure nothrow @nogc
    {
        if (record >= seen._undecided)
            return seen._undecidedPeriod;
        const after = lowerBoundBy!((in Turn t) => t.record)(_turns, 0, seen._turns, record + 1);
        return after == 0 ? 0 : _turns[after - 1].period;
    }

    //! Lets its memory go
    void clear() nothrow @nogc
    {
        _turns.clear();
        _current = 0;
    }
}

@("PeriodList: the period turns at a record; a reader sees the turns it took")
unittest
{
    PeriodList list;
    const before = list.seen;
    assert(before.none && !list.seen(3).none && list.periodOf(3, list.seen(3)) == 1 && list.periodOf(2, list.seen(3)) == 0);
    list.turn(3, 1);
    list.turn(5, -2);
    list.turn(6, 0);
    assert(list.current == -1 && list.periodOf(2, list.seen) == 0 && list.periodOf(4, list.seen) == 1
        && list.periodOf(9, list.seen) == -1);
    assert(list.periodOf(9, before) == 0);
    list.clear();
    assert(list.seen.none && list.current == 0);
}
