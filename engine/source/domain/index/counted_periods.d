//! The days of a log whose times have no date (clock_days), the years of one whose dates have no year (calendar_years), counted
//! as it loads. The way of such a time: a format gives it as written, in the year 2000 (TimeKind); times_to_count reads those
//! that tell a turn; the store gives them to CountedPeriods in the order of the records; Records.timeOf and decode add the
//! day or year of the record, so that whoever orders, finds or subtracts times reads them go on past midnight and the New
//! Year; who writes the time of a record out takes the years off again (log_core.log_message.asWritten; a time of day needs
//! nothing). A Time of an MCP program is written with its years: the text of the API says so (Log.md). It is switched off in
//! one place: the store counts what times_to_count.CountedTimes tells it to.
module domain.index.counted_periods;

import domain.index.calendar_years : CalendarYears;
import domain.index.clock_days : ClockDays, dayLength;
import domain.index.period_list : PeriodList;
import domain.index.times_to_count : TimesToCount;
import log_core.log_message : isCounted, noYearLength, TimeKind;

//! One writer (add) and any number of readers, each by the Seen taken with its records
struct CountedPeriods
{
    alias Seen = PeriodList.Seen;

    private bool _ofYears; // else of days
    private ClockDays _days;
    private CalendarYears _years;

    private ulong _date; // TimesToCount.date of the last records

    //! @param kind - of the times (isCounted)
    this(TimeKind kind) pure nothrow @nogc @safe
    in (isCounted(kind))
    {
        _ofYears = kind == TimeKind.LocalNoYear;
    }

    //! Counts the records from `first` on, above those of every call before, by their times
    void add(size_t most)(size_t first, ref const TimesToCount!most times, size_t count) nothrow @nogc
    {
        _date = times.date;
        if (!times.any)
            return;
        foreach (i, ns; times.ns[0 .. count])
            if (ns != times.noTime)
                add(first + i, ns);
    }

    private void add(size_t record, long ns) nothrow @nogc
    {
        if (_ofYears)
            _years.add(record, ns);
        else
            _days.add(record, ns);
    }

    //! The date the next records go on from (CountedTimes.scan)
    ulong date() const pure nothrow @nogc @safe
    {
        return _date;
    }

    //! What is known now: a reader takes it with its records
    Seen seen() const pure nothrow @nogc
    {
        return _ofYears ? _years.seen : _days.seen;
    }

    //! @returns the record from which on what is counted may turn out other; size_t.max: none
    size_t decided() const pure nothrow @nogc @safe
    {
        return _ofYears ? size_t.max : _days.decided;
    }

    //! @returns the ns to add to the time of the record as written: its day or year, as `seen` knows it
    long addedTo(size_t record, Seen seen) const pure nothrow @nogc
    {
        return _ofYears ? _years.yearOf(record, seen) * noYearLength : _days.dayOf(record, seen) * dayLength;
    }

    //! Lets its memory go
    void clear() nothrow @nogc
    {
        _days.clear();
        _years.clear();
        _date = 0;
    }
}

@("CountedPeriods: the days of times with no date, the years of dates with no year")
unittest
{
    import log_core.log_message : noYearStart;

    enum long hour = 3_600_000_000_000;
    auto days = CountedPeriods(TimeKind.LocalNoDate);
    days.add(0, noYearStart + 18 * hour);
    days.add(1, noYearStart + 9 * hour);
    assert(days.addedTo(0, days.seen) == 0 && days.addedTo(1, days.seen) == 24 * hour && days.decided == 1);

    auto years = CountedPeriods(TimeKind.LocalNoYear);
    years.add(0, noYearStart + 365 * 24 * hour);
    years.add(1, noYearStart);
    assert(years.addedTo(0, years.seen) == 0 && years.addedTo(1, years.seen) == 366 * 24 * hour && years.decided == size_t.max);
}
