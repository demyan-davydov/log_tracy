//! What a value of the record sets carries besides itself (Caveats): the logs it related by
//! clocks not aligned (log_algebra/clock), the logs of a time since boot alone that times given were laid on, whether two
//! were related with the days or years of one counted from its first record, whether an operation over a growing log left
//! records undecided in it, and the logs whose earlier records (the head of a stream, cut by its
//! ring) were gone when it was made of them: a closing alone may have had its opening there, a run
//! or a count may be cut. They are about how an answer was found, so an empty value and no
//! value have them too. A value and its caveats go together (Caveated): an operation takes its
//! operands so and joins their caveats into its result; a flag, not a count, so that a value
//! joined with itself or cut keeps a true caveat (which records and how many: the operation
//! again, asked for the undecided ones). The log sources (log_algebra/log_source) see values
//! without them.
module log_algebra.caveats;

import domain.document_id : DocumentId;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading;

//! @brief The caveats of a value: none (Caveats.init) mostly
struct Caveats
{
    immutable(DocumentId)[] unaligned; //!< logs related by their time while their clocks are not aligned, in order
    bool undecided; //!< an operation the value was made of left records undecided (a growing log)
    //! Two logs were related by their time while the days or the years of one are counted from its first record
    //! (LogClock.datesCounted): times written alike may be days or years apart
    bool datesCounted;
    immutable(DocumentId)[] trimmed; //!< logs whose earlier records were gone when the value was made of them, in order
    //! Logs of a time since boot alone that times given, of no log, were laid on (layingGiven), in order: each on its
    //! own, related to no other
    immutable(DocumentId)[] givenSinceBoot;

    //! @returns true if there are none
    bool empty() const pure nothrow @nogc
    {
        return unaligned.length == 0 && !undecided && trimmed.length == 0 && !datesCounted
            && givenSinceBoot.length == 0;
    }

    //! @returns the caveats of both
    Caveats join(const Caveats other) const pure nothrow
    {
        return Caveats(joined(unaligned, other.unaligned), undecided || other.undecided,
            datesCounted || other.datesCounted, joined(trimmed, other.trimmed), joined(givenSinceBoot, other.givenSinceBoot));
    }

    // The logs of both, each in order, once each and in order
    private static immutable(DocumentId)[] joined(immutable(DocumentId)[] a, immutable(DocumentId)[] b) pure nothrow
    {
        if (b.length == 0)
            return a;
        if (a.length == 0)
            return b;
        immutable(DocumentId)[] logs;
        size_t i, j;
        while (i < a.length || j < b.length)
        {
            const fromA = j == b.length || (i < a.length && a[i].toInt <= b[j].toInt);
            const log = fromA ? a[i] : b[j];
            if (fromA)
                ++i;
            else
                ++j;
            if (logs.length == 0 || logs[$ - 1] != log)
                logs ~= log;
        }
        return logs;
    }

    //! @returns the caveat of a value made of `set` by `reading` of its log: the log if records of
    //!   `set` are before its first record left, gone (one that lost none is as whole as it was)
    static Caveats losing(const ComputedRecords set, in LogReading reading) pure nothrow
    {
        if (set.numbers.empty || set.numbers.at(0) >= reading.first)
            return Caveats.init;
        return headless(reading);
    }

    //! @returns the caveat of every record of the log by `reading`: the log if its head is gone
    static Caveats headless(in LogReading reading) pure nothrow
    {
        return reading.first == 0 ? Caveats.init : Caveats(trimmed: [reading.log.log]);
    }

    //! @returns the caveat of relating the logs of `a` and `b` by time: theirs if their clocks
    //!   are not aligned (log_algebra/clock.aligned), with `datesCounted` if so of them; else none: who checked an offset
    //!   related the counted days and years with it
    static Caveats relating(const LogReading a, const LogReading b) pure nothrow
    {
        import log_algebra.clock : aligned;

        if (aligned(a.log, a.clock, b.log, b.clock))
            return Caveats.init;
        const first = a.log.log.toInt <= b.log.log.toInt ? a.log.log : b.log.log;
        const second = first == a.log.log ? b.log.log : a.log.log;
        return Caveats([first, second]).join(comparing(a, b));
    }

    //! @returns the caveat of laying times given, of no log, on the log of `reading`: the log, if its time is since boot
    //!   alone (LogClock.bootTimeOnly): the times are taken as since its boot, and a date is none of them. Not an error:
    //!   a time since boot of the log itself (the start of a span) is given so too
    static Caveats layingGiven(in LogReading reading) pure nothrow
    {
        return reading.clock.bootTimeOnly ? Caveats(givenSinceBoot: [reading.log.log]) : Caveats.init;
    }

    //! @returns the caveat of comparing the times of the logs of `a` and `b` as they are, aligned or not: `datesCounted` if the
    //!   days or years of either are
    static Caveats comparing(const LogReading a, const LogReading b) pure nothrow @nogc
    {
        return Caveats(datesCounted: !a.log.sameLog(b.log) && (a.clock.datesCounted || b.clock.datesCounted));
    }
}

//! @brief A value of the record sets with its caveats: what an operation takes and gives
struct Caveated(T)
{
    T value;
    Caveats caveats; //!< none mostly
}

//! @returns the caveats of what is made of `set` by `reading` of its log: its own, and its records
//!   gone by then (Caveats.losing). Every operation that reads a set takes them so
Caveats caveatsBy(const Caveated!ComputedRecords set, in LogReading reading) pure nothrow
{
    return set.caveats.join(Caveats.losing(set.value, reading));
}

@("Caveats.join: the logs of both, once each and in order; undecided if either is")
unittest
{
    const a = Caveats([DocumentId(1), DocumentId(3)], true), b = Caveats([DocumentId(2), DocumentId(3)]);
    const both = a.join(b);
    assert(both.unaligned == [DocumentId(1), DocumentId(2), DocumentId(3)] && both.undecided);
    assert(a.join(a) == a, "a value joined with itself: the same caveats");
    assert(!b.join(b).undecided);
    assert(Caveats.init.empty && !a.empty && !Caveats(null, true).empty);
    assert(a.join(Caveats.init) == a);
}

@("Caveats.join: the logs trimmed of both, apart from those not aligned")
unittest
{
    Caveats a, b;
    a.trimmed = [DocumentId(2)];
    b.trimmed = [DocumentId(1), DocumentId(2)];
    b.unaligned = [DocumentId(3)];
    assert(a.join(b).trimmed == [DocumentId(1), DocumentId(2)] && a.join(b).unaligned == [DocumentId(3)]);
    assert(b.join(a) == a.join(b) && a.join(Caveats.init) == a && Caveats.init.join(a) == a);
    assert(!a.empty);
}

@("Caveats.join: the logs times given were laid on, apart from those not aligned")
unittest
{
    import log_algebra.clock : LogClock;
    import log_algebra.log_ref : LogRef;
    import log_core.log_message : TimeKind;

    static Caveats laidOn(uint log)
    {
        return Caveats.layingGiven(LogReading(LogRef(DocumentId(log), 1), 10, LogClock(TimeKind.SinceBoot)));
    }

    const two = laidOn(2).join(laidOn(1)), pair = Caveats([DocumentId(1), DocumentId(3)]);
    assert(two.givenSinceBoot == [DocumentId(1), DocumentId(2)] && two.unaligned.length == 0, "not related to each other");
    assert(!laidOn(1).empty && two.join(Caveats.init) == two);
    assert(two.join(pair).unaligned == pair.unaligned && two.join(pair).givenSinceBoot == two.givenSinceBoot);
    assert(Caveats.layingGiven(LogReading(LogRef(DocumentId(1), 1), 10, LogClock(TimeKind.Local))).empty, "a log of dates");
}

@("Caveats.losing, headless: the log if records of the set, or of the log, are gone")
unittest
{
    import log_algebra.log_ref : LogRef;
    import log_algebra.numbers : RecordNumbers;

    LogReading reading = LogReading(LogRef(DocumentId(4), 1), 10);
    const set = ComputedRecords(reading, RecordNumbers.of([5, 7]));
    assert(Caveats.losing(set, reading).empty && Caveats.headless(reading).empty);
    reading.first = 5;
    assert(Caveats.losing(set, reading).empty, "each of its records is there");
    assert(Caveats.headless(reading).trimmed == [DocumentId(4)]);
    reading.first = 6;
    assert(Caveats.losing(set, reading).trimmed == [DocumentId(4)]);
    assert(Caveats.losing(ComputedRecords(reading), reading).empty, "an empty set lost none");
}

@("Caveats.relating: the logs of two readings if their clocks are not aligned")
unittest
{
    import log_algebra.clock : LogClock;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_core.log_message : TimeKind;

    const utc1 = LogReading(LogRef(DocumentId(1), 1), 10, LogClock(TimeKind.Absolute));
    const utc2 = LogReading(LogRef(DocumentId(2), 1), 10, LogClock(TimeKind.Absolute));
    const local = LogReading(LogRef(DocumentId(3), 1), 10, LogClock(TimeKind.Local));
    assert(Caveats.relating(utc1, utc2).empty);
    assert(Caveats.relating(local, utc1).unaligned == [DocumentId(1), DocumentId(3)]);
    assert(Caveats.relating(local, local).empty, "one log");

    const noDate = LogReading(LogRef(DocumentId(4), 1), 10, LogClock(TimeKind.LocalNoDate));
    const noYear = LogReading(LogRef(DocumentId(5), 1), 10, LogClock(TimeKind.LocalNoYear));
    assert(!Caveats.relating(local, utc1).datesCounted);
    const both = Caveats.relating(noYear, noDate);
    assert(both.unaligned == [DocumentId(4), DocumentId(5)] && both.datesCounted);
    assert(Caveats.relating(utc1, noDate).datesCounted);
    assert(Caveats.comparing(noDate, noYear) == Caveats(datesCounted: true));
    assert(Caveats.comparing(noDate, noDate).empty && Caveats.comparing(local, utc1).empty);
}
