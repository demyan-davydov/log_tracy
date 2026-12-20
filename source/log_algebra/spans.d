//! Spans of records: blocks, runs by gaps, neighbourhoods. A span is a run of records of one
//! log; the computation that made it puts beside it its time (in the log's own time) and, for
//! a block, its status and depth. Its key is not there: a set of spans keeps the key it was
//! made by. A set of spans keeps them apart (blocks nest): they are joined only where records
//! within them are asked for (mergedIntervals).
module log_algebra.spans;

import domain.document_id : DocumentId;
import log_algebra.clock : LogClock;
import log_algebra.key : Key;
import log_algebra.log_ref : LogReading;
import utils.interval_set : Interval;

//! A time not known: a span made by counting records has none until it is computed
enum long noTime = long.min;

//! What a span is, of a block mostly (Block)
enum SpanStatus
{
    closed, //!< a run of records with its end: a block closed, a run by gaps, a neighbourhood
    unclosed, //!< a block opened and not closed to the end of its base (on a growing log: still going, its set marked undecided)
    orphanClose, //!< a close without an opening
    overLimit, //!< a closed block longer than its limit (maxSpan)
}

//! The time of a span in its log's own time (its clock not applied): the least and the most of
//! the times its computation read (a clock may go back); noTime where none is known
struct SpanTime
{
    long start = noTime;
    long end = noTime;

    //! @returns true if both its ends are known
    bool known() const pure nothrow @nogc @safe
    {
        return start != noTime && end != noTime;
    }
}

//! What a block has of its own; of a run by gaps or a neighbourhood, Block.init (closed, 0)
struct Block
{
    SpanStatus status;
    uint depth; //!< how many blocks of its key it is nested in (0: none)
}

//! A run of records of one log, the core of a span, with the parts its computation put beside it:
//! its time (what relations in time compare; of a run by gaps it is not found again from its
//! records) and what it has of a block
struct Span
{
    DocumentId log;
    // Its records [from, to), as every range of from and to (first and last: both in). It was {first, length} until
    // 2026-12-20, beside ranges of [from, to) a program gives: an offset and a length read as two ends
    size_t from; //!< its first record; of a span of none, where it stands
    size_t to; //!< the record after its last (from of a span of none)
    SpanTime time;
    Block block;

    //! @returns how many records it reaches over, to - from
    size_t count() const pure nothrow @nogc @safe
    {
        return to - from;
    }

    //! @returns its last record, to - 1; of a span of none, the one before where it stands
    size_t last() const pure nothrow @nogc @safe
    {
        return to - 1;
    }

    //! @returns its records as an interval, from and last both in; of a span of none, no interval: look at its count
    //!   first
    Interval records() const pure nothrow @nogc @safe
    {
        return Interval(from, last);
    }
}

//! @brief Spans, ordered by their log, first record, and last record descending (a block
//! before the ones nested in it), with the reading of each of their logs (its generation:
//! spans of a log read anew no longer hold) and the key they were made by (blocks, runs by
//! gaps: what durations reads of their first records). Immutable: copies share the arrays
struct SpanSet
{
    private immutable(Span)[] _spans;
    private immutable(LogReading)[] _readings; // one per log, in the order of the logs
    private Key _key;

    //! @returns the spans `spans`, in any order, ordered; `readings` has the reading of each of
    //!   their logs (more are dropped; of no spans, all are kept: an empty set still tells the log
    //!   it was found in; kept without their clocks: the times of spans are their logs' own, and
    //!   hold whatever clock a log is read by later); `key`: the key they were made by (Key.none:
    //!   none)
    //! @throws CoreException (internal) if a span's log has no reading
    static SpanSet of(const(Span)[] spans, const(LogReading)[] readings, const Key key)
    {
        import log_algebra.core_error : internalFault;
        import std.algorithm.searching : canFind, countUntil;
        import std.exception : assumeUnique;

        auto set = ordered(spans);
        LogReading[] kept;
        if (spans.length == 0) // none: the logs it was found in, each once
            foreach (ref given; readings)
                if (!kept.canFind!(r => r.log.log == given.log.log))
                {
                    LogReading reading = given;
                    reading.clock = LogClock.init;
                    kept ~= reading;
                }
        foreach (ref span; set._spans)
        {
            if (kept.length && kept[$ - 1].log.log == span.log)
                continue;
            const at = readings.countUntil!(r => r.log.log == span.log);
            if (at < 0)
                throw internalFault("spans", "no reading of log " ~ span.log.toString ~ " of a span");
            LogReading reading = readings[at];
            reading.clock = LogClock.init; // the times of spans are their log's own: no clock to hold
            kept ~= reading;
        }
        set._readings = assumeUnique(kept);
        set._key = key;
        return set;
    }

    //! @returns the spans `spans` (some of these, in any order) with the readings of their logs
    //!   and the key of this set: what an operation that picks spans of a set gives
    SpanSet withSpans(const(Span)[] spans) const
    {
        return of(spans, _readings, _key);
    }

    //! @returns the key the spans were made by
    Key key() const pure nothrow @nogc
    {
        return _key;
    }

    //! @returns the log of a set of one log (of no spans too: the log they were found in); every
    //!   operation of one log gives such a set (blocks, gapRuns, what picks or relates them)
    //! @throws CoreException (internal), named by `where`, for a set of no log or of several
    DocumentId onlyLog(string where) const
    {
        import log_algebra.core_error : internalFault;
        import std.format : format;

        if (_readings.length != 1)
            throw internalFault(where, format!"a set of spans of %s logs, not one"(_readings.length));
        return _readings[0].log.log;
    }

    //! @returns the reading of each log of the spans, in the order of the logs
    immutable(LogReading)[] readings() const pure nothrow @nogc
    {
        return _readings;
    }

    //! @returns true and the reading of the log `log` in `reading` if the set has spans of it,
    //!   with the clock `clock` the evaluation reads the log by: the spans keep none (their times
    //!   are the log's own), what puts them with records or a log of the evaluation agrees on it
    bool readingOf(DocumentId log, in LogClock clock, out LogReading reading) const pure nothrow @nogc
    {
        foreach (ref one; _readings)
            if (one.log.log == log)
            {
                reading = one;
                reading.clock = clock;
                return true;
            }
        return false;
    }

    private static SpanSet ordered(const(Span)[] spans) pure
    {
        import std.algorithm.sorting : sort;
        import std.algorithm.mutation : SwapStrategy;

        import std.exception : assumeUnique;

        auto sorted = spans.dup;
        sorted.sort!((a, b) => a.log.toInt != b.log.toInt ? a.log.toInt < b.log.toInt
            : a.from != b.from ? a.from < b.from : a.to > b.to, SwapStrategy.stable);
        return SpanSet(assumeUnique(sorted));
    }

    //! @returns how many spans there are
    size_t length() const pure nothrow @nogc
    {
        return _spans.length;
    }

    //! @returns the spans, in order
    immutable(Span)[] spans() const pure nothrow @nogc
    {
        return _spans;
    }

    //! @returns the spans of the log `log`
    SpanSet ofLog(DocumentId log) const pure nothrow @nogc
    {
        const first = firstOfLog(log.toInt), end = firstOfLog(log.toInt + 1L);
        foreach (i, ref reading; _readings)
            if (reading.log.log == log)
                return SpanSet(_spans[first .. end], _readings[i .. i + 1], _key);
        return SpanSet.init;
    }

    // The position of the first span of a log numbered `log` or more: they are ordered by log
    private size_t firstOfLog(long log) const pure nothrow @nogc
    {
        size_t low = 0, high = _spans.length;
        while (low < high)
        {
            const middle = low + (high - low) / 2;
            if (_spans[middle].log.toInt < log)
                low = middle + 1;
            else
                high = middle;
        }
        return low;
    }

    //! @returns the records of the spans of the log `log`, as the fewest disjoint intervals in order
    Interval[] mergedIntervals(DocumentId log) const pure nothrow
    {
        Interval[] merged;
        foreach (ref span; ofLog(log)._spans) // by their first record
        {
            if (span.count == 0)
                continue; // no record
            if (merged.length && (merged[$ - 1].last == size_t.max || span.from <= merged[$ - 1].last + 1))
            {
                if (span.last > merged[$ - 1].last)
                    merged[$ - 1].last = span.last;
            }
            else
                merged ~= span.records;
        }
        return merged;
    }
}

version (unittest)
{
    private Span span(uint log, size_t first, size_t last, SpanStatus status = SpanStatus.closed)
    {
        Span s;
        s.log = DocumentId(log);
        s.from = first;
        s.to = last + 1;
        s.block.status = status;
        return s;
    }

    private SpanSet setOf(const(Span)[] spans)
    {
        import log_algebra.log_ref : LogRef;

        LogReading[] readings;
        foreach (log; [1u, 2u, 3u])
            readings ~= LogReading(LogRef(DocumentId(log), 1), 100);
        return SpanSet.of(spans, readings, Key.none);
    }

    private Interval[] recordsOf(const SpanSet set)
    {
        Interval[] all;
        foreach (ref s; set.spans)
            all ~= s.records;
        return all;
    }
}

@("SpanSet.of: by log, first record, the outer of nested spans first; none joined")
unittest
{
    const set = setOf([span(2, 0, 1), span(1, 10, 12), span(1, 5, 6), span(1, 5, 20), span(1, 5, 6)]);
    assert(set.length == 5, "nested and equal spans are kept apart");
    assert(set.spans[0].log == DocumentId(1) && set.spans[4].log == DocumentId(2));
    assert(recordsOf(set)[0 .. 4] == [Interval(5, 20), Interval(5, 6), Interval(5, 6), Interval(10, 12)]);
    assert(setOf(null).length == 0);
}

@("SpanSet: the key it was made by kept by ofLog and withSpans; withSpans keeps the readings of its logs")
unittest
{
    import log_algebra.key : KeyKind;
    import log_algebra.log_ref : LogRef;

    const readings = [LogReading(LogRef(DocumentId(1), 1), 100), LogReading(LogRef(DocumentId(2), 3), 50)];
    const set = SpanSet.of([span(1, 0, 1), span(2, 3, 4)], readings, Key.byColumns(["ecu"]));
    assert(set.key.kind == KeyKind.columns && set.key.columns == ["ecu"]);
    assert(set.ofLog(DocumentId(1)).key.columns == ["ecu"]);
    const some = set.withSpans([set.spans[1]]);
    assert(some.length == 1 && some.key.columns == ["ecu"]);
    assert(some.readings.length == 1 && some.readings[0] == readings[1], "the readings of the logs of its spans");
    assert(SpanSet.init.key.kind == KeyKind.none);
}

@("SpanSet.readingOf: the reading of a log of its spans with the clock an evaluation reads it by")
unittest
{
    import log_algebra.log_ref : LogRef;
    import log_core.log_message : TimeKind;

    const clock = LogClock(TimeKind.Local, 3_600, true);
    LogReading given = LogReading(LogRef(DocumentId(1), 2), 100);
    given.clock = clock;
    const set = SpanSet.of([span(1, 0, 1)], [given], Key.none);
    LogReading reading;
    assert(set.readingOf(DocumentId(1), clock, reading) && reading == given, "its clock put back");
    assert(!set.readingOf(DocumentId(2), clock, reading), "no spans of the log");
}

@("SpanSet.ofLog: the spans of one log, in their order")
unittest
{
    const set = setOf([span(2, 0, 1), span(1, 10, 12), span(2, 4, 4), span(1, 5, 6)]);
    assert(recordsOf(set.ofLog(DocumentId(2))) == [Interval(0, 1), Interval(4, 4)]);
    assert(recordsOf(set.ofLog(DocumentId(1))) == [Interval(5, 6), Interval(10, 12)]);
    assert(set.ofLog(DocumentId(3)).length == 0);
}

@("SpanSet.mergedIntervals: the records of a log's spans, overlapping and adjacent ones joined")
unittest
{
    const set = setOf([span(1, 5, 20), span(1, 6, 7), span(1, 21, 25), span(1, 30, 31), span(2, 0, 100),
        span(1, 28, 30)]);
    assert(set.mergedIntervals(DocumentId(1)) == [Interval(5, 25), Interval(28, 31)]);
    assert(set.mergedIntervals(DocumentId(2)) == [Interval(0, 100)]);
    assert(set.mergedIntervals(DocumentId(3)) == null);
}

@("SpanSet.of: the reading of each log of the spans, kept; one missing is a fault")
unittest
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_ref : LogRef;
    import std.exception : collectException;

    const one = LogReading(LogRef(DocumentId(1), 3), 50), two = LogReading(LogRef(DocumentId(2), 1), 7);
    const set = SpanSet.of([span(2, 0, 1), span(1, 4, 5)], [two, one, LogReading(LogRef(DocumentId(9), 1), 1)],
        Key.none);
    assert(set.readings == [one, two], "the logs of the spans, in order");
    LogReading reading;
    assert(set.readingOf(DocumentId(1), LogClock.init, reading) && reading == one);
    assert(!set.readingOf(DocumentId(9), LogClock.init, reading), "a log without spans");
    assert(set.ofLog(DocumentId(2)).readings == [two], "a log's spans keep its reading");
    auto e = collectException!CoreException(SpanSet.of([span(1, 0, 0)], null, Key.none));
    assert(e !is null && e.error.kind == CoreErrorKind.internal);
}

@("SpanSet.mergedIntervals: a span of none adds no record, at the first record of the log too")
unittest
{
    const none = Span(log: DocumentId(1), from: 0, to: 0), between = Span(log: DocumentId(1), from: 6, to: 6);
    assert(setOf([none, span(1, 5, 5), between, span(1, 7, 8)]).mergedIntervals(DocumentId(1))
        == [Interval(5, 5), Interval(7, 8)], "nothing joins over a span of none");
    assert(setOf([none]).mergedIntervals(DocumentId(1)) == null);
}

@("SpanSet.mergedIntervals: a span up to the last number joins the ones in it")
unittest
{
    assert(setOf([span(1, 1, size_t.max), span(1, 5, 6)]).mergedIntervals(DocumentId(1)) == [Interval(1, size_t.max)]);
}

@("SpanSet.of: the readings of its logs without their clocks: the times of spans are the logs' own")
unittest
{
    import log_algebra.clock : LogClock;
    import log_algebra.log_ref : LogRef;
    import log_core.log_message : TimeKind;

    const shifted = LogReading(LogRef(DocumentId(1), 3), 50, LogClock(TimeKind.Local, 5, true), true);
    const set = SpanSet.of([span(1, 0, 1)], [shifted], Key.none);
    assert(set.readings[0].clock == LogClock.init && set.readings[0].snapshot == 50 && set.readings[0].growing);
}

@("SpanSet.of: of no spans, the readings given kept: an empty set still tells its log")
unittest
{
    import log_algebra.log_ref : LogRef;

    const base = LogReading(LogRef(DocumentId(1), 3), 50);
    const none = SpanSet.of(null, [base], Key.none);
    assert(none.length == 0 && none.readings == [base]);
    LogReading reading;
    assert(none.readingOf(DocumentId(1), LogClock.init, reading) && reading == base);
    const some = SpanSet.of([span(1, 0, 1)], [base], Key.none);
    assert(some.withSpans(null).readings == [base], "none picked: still of its log");
}


@("SpanSet.onlyLog: the log of a set of one log, of no spans too; of none or of several an internal fault")
unittest
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_ref : LogRef;
    import std.exception : collectException;

    const one = LogReading(LogRef(DocumentId(1), 1), 100), two = LogReading(LogRef(DocumentId(2), 1), 50);
    assert(SpanSet.of([span(1, 0, 1)], [one], Key.none).onlyLog("starts") == DocumentId(1));
    assert(SpanSet.of(null, [one], Key.none).onlyLog("starts") == DocumentId(1), "no spans: the log they were found in");
    foreach (set; [SpanSet.init, SpanSet.of([span(1, 0, 1), span(2, 3, 4)], [one, two], Key.none)])
    {
        auto e = collectException!CoreException(set.onlyLog("starts"));
        assert(e !is null && e.error.kind == CoreErrorKind.internal && e.error.where == "starts");
    }
}
