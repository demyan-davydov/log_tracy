//! How the times are read that the days or years of a log are counted by (domain/index/counted_periods) as it loads: with the
//! records, of a format whose scan reads them (ScanTimedFormat), or only where the date changes (DatedFormat), which leaves
//! the records of one date unread. Off the lock of the store: what is found goes with its bunch.
module domain.index.times_to_count;

import log_core.column_lookup : firstTimeColumn;
import log_core.log_format : DatedFormat, LogFormat, ScanResult, ScanTimedFormat;
import log_core.log_message : isCounted, TimeKind;

import std.typecons : Rebindable;

//! The times to count by of a bunch of `most` records at most
struct TimesToCount(size_t most)
{
    bool any; //!< false: nothing to count, `ns` isn't filled
    long[most] ns; //!< of each record, as written; noTime: nothing to count by, it has no such time or is of the date before
    ulong date; //!< the key of the date of the last record with a time so far (DatedFormat.dateKeysOf), 0: not known

    enum long noTime = ScanTimedFormat.noTime;
}

//! The reader of the times to count by of one format
struct CountedTimes
{
    //! Of the times counted, that of the Time column; None: the format has none, nothing to count. Set only with one of the
    //! readers below
    private TimeKind _kind;
    private Rebindable!(const LogFormat) _format;
    private Rebindable!(const ScanTimedFormat) _withRecords;
    private Rebindable!(const DatedFormat) _whereDateChanges;

    //! @param format - with a Time column, one record for each found (no PartedFormat)
    this(const LogFormat format) nothrow
    {
        const kind = format.columns[firstTimeColumn(format.columns)].timeKind;
        if (!isCounted(kind))
            return;
        if (kind == TimeKind.LocalNoYear)
            _whereDateChanges = cast(const DatedFormat) format;
        if (_whereDateChanges.get !is null && !_whereDateChanges.givesDateKeys)
            _whereDateChanges = null;
        if (_whereDateChanges.get is null)
            _withRecords = cast(const ScanTimedFormat) format;
        if (_whereDateChanges.get !is null || _withRecords.get !is null)
        {
            _kind = kind;
            _format = format;
        }
    }

    TimeKind kind() const pure nothrow @nogc @safe
    {
        return _kind;
    }

    //! @brief LogFormat.scanRecords of the format, with the times to count by. Of a kind only
    //! @param dateBefore - TimesToCount.date of the records before these, 0 at the first one
    ScanResult scan(size_t most)(const(ubyte)[] data, size_t from, ref size_t[most] offsets, bool final_, ulong dateBefore,
        ref TimesToCount!most times) const nothrow @nogc
    in (_kind != TimeKind.None)
    {
        if (_withRecords.get !is null)
        {
            const found = _withRecords.scanTimes(data, from, offsets[], times.ns[], final_);
            times.any = found.count != 0;
            return found;
        }
        const found = _format.scanRecords(data, from, offsets[], final_);
        ulong[most] keys = void;
        _whereDateChanges.dateKeysOf(data, offsets[0 .. found.count], keys[0 .. found.count]);
        times.date = dateBefore;
        times.any = !allAre(keys[0 .. found.count], dateBefore);
        if (times.any)
            readNewDates(data, offsets[0 .. found.count], keys[0 .. found.count], times);
        return found;
    }

    // The time of each record whose date isn't that of the record with a time before it
    private void readNewDates(size_t most)(const(ubyte)[] data, const(size_t)[] offsets, const(ulong)[] keys,
        ref TimesToCount!most times) const nothrow @nogc
    {
        times.any = false;
        foreach (i, key; keys)
        {
            times.ns[i] = times.noTime;
            if (key == DatedFormat.noDate || (key != 0 && key == times.date))
                continue;
            long ns;
            TimeKind kind;
            if (!_whereDateChanges.timeOf(data, offsets[i], ns, kind) || kind != _kind)
                continue;
            times.ns[i] = ns;
            times.date = key;
            times.any = true;
        }
    }
}

// All the keys at once, with no branch of each: the records of a bunch are nearly always of the date before
private bool allAre(const(ulong)[] keys, ulong date) pure nothrow @nogc @safe
{
    ulong other = date == 0;
    foreach (key; keys)
        other |= key ^ date;
    return other == 0;
}

@("CountedTimes: only the times where the date changes are read; a line with its year and one of no time leave the date")
unittest
{
    import formats.dmesg : DmesgFormat;
    import formats.logcat : LogcatFormat;

    const format = new LogcatFormat(LogcatFormat.Variant.Threadtime);
    const times = CountedTimes(format);
    assert(times.kind == TimeKind.LocalNoYear);
    enum line = " 10:00:00.000  1  2 I Tag: x\n";
    const data = cast(const(ubyte)[])("12-30" ~ line ~ "12-30" ~ line ~ "2025-12-31" ~ line ~ "12-31 no time\n" ~ "12-30" ~ line
        ~ "12-31" ~ line);
    size_t[8] offsets;
    TimesToCount!8 all;
    const found = times.scan(data, 0, offsets, true, 0, all);
    assert(found.count == 6 && all.any);
    foreach (i; 0 .. 6)
        assert((all.ns[i] != all.noTime) == (i == 0 || i == 5));
    // The next records of the same date: nothing to count
    TimesToCount!8 next;
    const last = data[offsets[5] .. $];
    assert(times.scan(last, 0, offsets, true, all.date, next).count == 1 && !next.any && next.date == all.date);

    assert(CountedTimes(new DmesgFormat(DmesgFormat.Variant.Monotonic)).kind == TimeKind.None);
}
