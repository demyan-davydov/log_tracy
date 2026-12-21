//! The days of a log whose times are times of a day with no date (TimeKind.LocalNoDate): they start again at every
//! midnight, so the record at 00:01 after one at 23:59 is of the next day. ClockDays takes the times in the order of the
//! records, as the store appends them, and keeps where the day changes; the store adds the day to the time it reads
//! (Records.timeOf, decode), so that 00:01 is 24:01 to whoever orders, finds or subtracts times, and is still
//! written 00:01. A quiet day or more leaves no trace in such times: it isn't counted.
module domain.index.clock_days;

import utils.chunked_array : ChunkedArray, lowerBoundBy;

//! ns in a day
enum long dayLength = 24 * hour;

private enum long hour = 3_600_000_000_000, minute = hour / 60;

//! @brief The day of each record, 0 that of the first one with a time (a record late may be of the day before: -1). A step
//! back is the next day, but for the records that come late (of another thread, another clock, a clock put back):
//! - one of an hour or less is none;
//! - nearly a day forward (more than 23 hours) is a record of the day before, late over midnight;
//! - one after which the time jumps back to where it was, to the minute, within `soon` records is none. A jump takes more
//!   than half of the step at once: hours that pass one by one are of a new day.
//! Until the records after a step back tell which it is, it is a new day to who reads the days now (Seen), and may be none to
//! who reads them later: what is kept of the times is kept of the records before `decided` only.
//! One writer (add) and any number of readers, each by the Seen taken with its records: a change once written stays
struct ClockDays
{
    //! The records after a step back the return is waited for
    enum uint soon = 16;

    //! The most changes kept, the days stay as they are after them: past any log, only clocks mixed up beyond the rules
    //! come here. It bounds the memory, and the days: a time in ns holds that many
    enum size_t mostChanges = 1 << 16;

    //! What was known of the days when it was taken: the same days for as long as it is kept
    static struct Seen
    {
        private size_t _changes;
        private size_t _undecided = size_t.max; // the first record of a step back not known to be a new day yet
        private int _undecidedDay;

        //! @returns true if every record is of the day 0
        bool sameDay() const pure nothrow @nogc @safe
        {
            return _changes == 0 && _undecided == size_t.max;
        }
    }

    private static struct Change
    {
        size_t record; // the first of the day
        int day;
    }

    // A step back that may be a new day or records come late
    private static struct StepBack
    {
        size_t record; // the first after it
        long ns; // its time
        long before; // the time before it
        uint stayed; // the records since, with it; 0: there is no such step
    }

    private ChunkedArray!(Change, 10) _changes;
    private int _day; // by the changes
    private bool _any; // a time came
    private long _last; // the time before, as written
    private StepBack _step;

    //! @param record - above that of every call before
    //! @param ns - its time as written: a time of a day
    void add(size_t record, long ns) nothrow @nogc
    {
        scope (exit)
        {
            _last = ns;
            _any = true;
        }
        if (!_any)
            return;
        const step = ns - _last;
        if (_step.stayed != 0)
        {
            if (step > (_step.before - _step.ns) / 2 && ns >= _step.before - minute && ns <= _step.before + minute)
            {
                _step = StepBack.init;
                return;
            }
            if (step >= -hour && step <= 23 * hour && ++_step.stayed <= soon)
                return;
            change(_step.record, 1);
            _step = StepBack.init;
        }
        if (step < -23 * hour)
            change(record, 1);
        else if (step > 23 * hour)
            change(record, -1);
        else if (step < -hour)
            _step = StepBack(record, ns, _last, 1);
    }

    //! What is known of the days now: a reader takes it with its records
    Seen seen() const pure nothrow @nogc
    {
        if (_step.stayed == 0 || _changes.length >= mostChanges)
            return Seen(_changes.length);
        return Seen(_changes.length, _step.record, _day + 1);
    }

    //! @returns the record from which on the days may turn out others; size_t.max: none
    size_t decided() const pure nothrow @nogc @safe
    {
        return _step.stayed == 0 ? size_t.max : _step.record;
    }

    //! @returns the day of the record as `seen` knows it; below 0 before the day of the first one
    int dayOf(size_t record, Seen seen) const pure nothrow @nogc
    {
        if (record >= seen._undecided)
            return seen._undecidedDay;
        const after = lowerBoundBy!((in Change c) => c.record)(_changes, 0, seen._changes, record + 1);
        return after == 0 ? 0 : _changes[after - 1].day;
    }

    //! Lets its memory go
    void clear() nothrow @nogc
    {
        _changes.clear();
        _day = 0;
        _any = false;
        _step = StepBack.init;
    }

    // Lost at the limit or with no memory: the day stays
    private void change(size_t record, int by) nothrow @nogc
    {
        if (_changes.length < mostChanges && _changes.append(Change(record, _day + by)))
            _day += by;
    }
}

version (unittest)
{
    // The days of the records at `times` ("22:00" or "22:00:05"), as known after the last one
    private int[] daysOf(string[] times)
    {
        import std.algorithm : map, splitter;
        import std.array : array;
        import std.conv : to;

        ClockDays days;
        foreach (i, time; times)
        {
            long ns, unit = hour;
            foreach (part; time.splitter(':'))
            {
                ns += part.to!long * unit;
                unit /= 60;
            }
            days.add(i, ns);
        }
        int[] all;
        foreach (i; 0 .. times.length)
            all ~= days.dayOf(i, days.seen);
        return all;
    }
}

@("ClockDays: a step back is the next day")
unittest
{
    assert(daysOf(["22:00", "23:59", "00:01", "03:10"]) == [0, 0, 1, 1]);
    assert(daysOf(["18:00", "09:00", "17:00", "08:00"]) == [0, 1, 1, 2], "quiet nights");
    assert(daysOf(["10:00", "20:00", "20:00", "23:00"]) == [0, 0, 0, 0]);
    assert(daysOf([]) == []);
}

@("ClockDays: records late, over midnight too, are of their own day")
unittest
{
    assert(daysOf(["10:00", "09:30", "10:01"]) == [0, 0, 0]);
    assert(daysOf(["22:00", "23:59:59", "00:00:01", "23:59:58"]) == [0, 0, 1, 0], "the last one late");
    assert(daysOf(["00:00:01", "23:59:59", "00:00:02", "10:00"]) == [0, -1, 0, 0], "the second one late");
    assert(daysOf(["10:00", "08:30", "10:01", "10:02"]) == [0, 0, 0, 0], "more than an hour late");
    assert(daysOf(["02:30", "01:00", "01:30", "02:40"]) == [0, 1, 1, 1], "not to the minute: another day");
    assert(daysOf(["10:00", "08:55", "09:20", "09:40", "10:00"]) == [0, 1, 1, 1, 1], "no jump back");
}

@("ClockDays: two clocks in one log make no days")
unittest
{
    string[] times;
    foreach (i; 0 .. 2000)
        times ~= i % 2 ? "07:00" : "10:00";
    foreach (day; daysOf(times)[0 .. $ - 1]) // nothing after the last one tells
        assert(day == 0);
}

@("ClockDays: a step back is a new day until a return; after `soon` records it stays one")
unittest
{
    ClockDays days;
    days.add(0, 18 * hour);
    const evening = days.seen;
    assert(evening.sameDay && days.decided == size_t.max);
    days.add(1, 9 * hour);
    const step = days.seen;
    assert(!step.sameDay && days.dayOf(0, step) == 0 && days.dayOf(1, step) == 1 && days.decided == 1);
    days.add(2, 18 * hour);
    assert(days.seen.sameDay && days.decided == size_t.max, "it came late");
    assert(days.dayOf(1, step) == 1, "the days taken stay");

    foreach (i; 0 .. ClockDays.soon)
        days.add(3 + i, 9 * hour + i);
    assert(days.decided == 3);
    days.add(3 + ClockDays.soon, 9 * hour + ClockDays.soon);
    assert(days.decided == size_t.max && days.dayOf(2, days.seen) == 0 && days.dayOf(3, days.seen) == 1);
    days.add(4 + ClockDays.soon, 18 * hour);
    assert(days.dayOf(4 + ClockDays.soon, days.seen) == 1, "too late to be a return");
    days.clear();
    assert(days.seen.sameDay);
}

@("ClockDays: the changes end at a limit, and the days with them")
unittest
{
    ClockDays days;
    foreach (i; 0 .. 3 * (ClockDays.mostChanges + 100)) // a midnight every three
        days.add(i, i % 3 == 0 ? 0 : i % 3 == 1 ? 12 * hour : 23 * hour + 1);
    assert(days.dayOf(size_t.max - 1, days.seen) == ClockDays.mostChanges);
    assert(long.max / dayLength > ClockDays.mostChanges + 366 * 40, "a time since 1970 holds them");
}
