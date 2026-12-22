//! The years of a log whose times have a date and no year (TimeKind.LocalNoYear: syslog, logcat): an earlier date than
//! that of the record before is of the next year. A quiet year leaves no trace in such times: it isn't counted.
module domain.index.calendar_years;

import domain.index.period_list : PeriodList;
import log_core.log_message : noYearLength, noYearStart;
import utils.time_steps : floorDiv;

private enum long dayLength = 86_400_000_000_000;
private enum int yearDays = noYearLength / dayLength; // 366

//! @brief The year of each record, 0 that of the first one with a time, by the dates alone: what the clock says is not looked
//! at, so a record of the date of the one before may be left out. By the step from the date before, the first rule that fits:
//! - a jump back from January 1 or December 31 that the log jumped to: a device whose clock isn't set writes them after a boot,
//!   and runs on from there, until it learns the date. That date is compared with the one before the boot: June 15, January 1,
//!   July 20 is of the years 0, 1, 0. The records with the clock not set keep the year the next rules gave them;
//! - nearly a year forward (January 1, December 31) is a record of the year before, late over the New Year;
//! - more than a month back is the next year;
//! - less is a record that came late, or logs put together: the same year.
//! A year is told at once and stays. One writer (add), readers as of PeriodList
struct CalendarYears
{
    private enum int late = 31; // days back that are no new year
    private enum int unsetRuns = 31; // days after January 1 a clock not set may run to after a boot
    private enum int lateOverNewYear = 2; // days
    private enum int farthest = 100; // years: a time in ns holds them; past any log, for times that are garbage

    private PeriodList _list;
    private int _last = -1; // the date before, a day of the year from 0; -1: none came
    // The date and the year before a jump to a New Year day; -1: the log isn't at one, or didn't jump there
    private int _dateBefore = -1;
    private int _yearBefore;

    //! @param record - above that of every call before
    //! @param ns - its time as written, in the year 2000
    void add(size_t record, long ns) nothrow @nogc
    {
        const date = cast(int) floorDiv(ns - noYearStart, dayLength);
        const last = _last;
        _last = date;
        if (last == -1 || date == last)
            return;
        const step = date - last;
        const distance = step < 0 ? -step : step;
        const jumped = distance > 1 && distance < yearDays - 1; // December 31 is next to January 1
        const atNewYear = date == 0 || date == yearDays - 1;

        if (_dateBefore != -1)
        {
            const year = date < _dateBefore - late ? _yearBefore + 1 : _yearBefore;
            if (date > unsetRuns && !atNewYear) // the clock is set, or it ran on: it was the New Year
                _dateBefore = -1;
            if (jumped && !atNewYear)
            {
                turnTo(record, year);
                return;
            }
        }
        const yearNow = _list.current;
        if (step >= yearDays - lateOverNewYear)
            turnTo(record, yearNow - 1);
        else if (step < -late)
            turnTo(record, yearNow + 1);
        if (jumped && _dateBefore == -1 && atNewYear)
        {
            _dateBefore = last;
            _yearBefore = yearNow;
        }
    }

    //! What is known of the years now: a reader takes it with its records
    PeriodList.Seen seen() const pure nothrow @nogc
    {
        return _list.seen;
    }

    //! @returns the year of the record as `seen` knows it; below 0 before the year of the first one
    int yearOf(size_t record, PeriodList.Seen seen) const pure nothrow @nogc
    {
        return _list.periodOf(record, seen);
    }

    //! Lets its memory go
    void clear() nothrow @nogc
    {
        this = CalendarYears.init;
    }

    private void turnTo(size_t record, int year) nothrow @nogc
    {
        if (year <= farthest && year >= -farthest)
            _list.turn(record, year - _list.current);
    }
}

version (unittest)
{
    // The years of the records at `dates` ("06-15"), as known after the last one
    private int[] yearsOf(string[] dates)
    {
        import log_core.text.text_parsing : noYear, toEpochNs;
        import std.conv : to;

        CalendarYears years;
        foreach (i, date; dates)
            years.add(i, toEpochNs(noYear, date[0 .. 2].to!uint, date[3 .. 5].to!uint, i % 24 * 3_600_000_000_000));
        int[] all;
        foreach (i; 0 .. dates.length)
            all ~= years.yearOf(i, years.seen);
        return all;
    }
}

@("CalendarYears: an earlier date is of the next year")
unittest
{
    assert(yearsOf(["12-30", "12-31", "01-01", "01-02", "03-01"]) == [0, 0, 1, 1, 1]);
    assert(yearsOf(["12-20", "01-01", "01-12", "06-01", "02-10"]) == [0, 1, 1, 1, 2], "quiet weeks and months");
    assert(yearsOf(["02-28", "02-29", "03-01"]) == [0, 0, 0]);
    assert(yearsOf(["01-01", "11-20", "11-21"]) == [0, 0, 0], "a clock set after the start of the log");
    assert(yearsOf([]) == []);
    // The dates of a real log, 2022 to 2026: the last year is quiet from August on, so not seen
    assert(yearsOf(["03-29", "05-09", "06-10", "08-22", "09-27", "05-14", "08-12", "09-08", "11-05", "12-13", "02-06", "04-30",
        "06-09", "10-07", "12-22", "01-30", "02-26", "06-10", "06-21", "08-06", "11-16"])
        == [0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3]);
}

@("CalendarYears: records late, over the New Year too, are of their own year")
unittest
{
    assert(yearsOf(["06-15", "06-14", "06-15", "05-25", "06-16"]) == [0, 0, 0, 0, 0]);
    assert(yearsOf(["12-31", "01-01", "12-31", "01-01", "01-02"]) == [0, 1, 0, 1, 1]);
    assert(yearsOf(["01-01", "12-31", "01-01", "01-02"]) == [0, -1, 0, 0], "the second one of the log");
    assert(yearsOf(["12-28", "01-01", "12-31", "01-01", "01-12", "03-01"]) == [0, 1, 0, 1, 1, 1], "after quiet days");
}

@("CalendarYears: a boot with the clock not set makes no year")
unittest
{
    assert(yearsOf(["06-15", "01-01", "07-20"]) == [0, 1, 0]);
    assert(yearsOf(["06-15", "01-01", "06-15", "01-01", "06-16", "01-01", "06-16"])[$ - 1] == 0, "booted again and again");
    assert(yearsOf(["11-20", "01-01", "02-10"]) == [0, 1, 1], "off over the New Year");
    assert(yearsOf(["06-15", "12-31", "06-15"]) == [0, 0, 0], "west of Greenwich");
    assert(yearsOf(["06-15", "12-31", "01-01", "06-15"]) == [0, 0, 1, 0], "over its midnight");
    assert(yearsOf(["01-20", "12-31", "01-20", "12-31", "01-20", "01-21", "02-02"]) == [0, 0, 0, 0, 0, 0, 0], "in January");
    assert(yearsOf(["01-20", "12-31", "01-01", "01-20", "01-21", "02-01", "02-02"]) == [0, 0, 1, 0, 0, 0, 0]);
    assert(yearsOf(["12-28", "01-03", "12-31", "01-03", "01-04"]) == [0, 1, 1, 1, 1], "a late one no boot leaves no year");
    assert(yearsOf(["06-15", "01-01", "01-02", "01-20", "01-01", "06-15"])[$ - 1] == 0, "it ran for days, twice");
}

@("CalendarYears: a limit that a time holds; the same years with the records of a date left out")
unittest
{
    assert((CalendarYears.farthest + 1) < (long.max - noYearStart) / noYearLength);
    string[] dates;
    foreach (i; 0 .. 1000)
        dates ~= i % 2 ? "09-01" : "05-01";
    assert(yearsOf(dates)[$ - 1] == CalendarYears.farthest);
    const every = yearsOf(["12-31", "12-31", "01-01", "01-01", "01-01", "06-01"]);
    assert([every[0], every[2], every[5]] == yearsOf(["12-31", "01-01", "06-01"]));
}
