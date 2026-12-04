//! The operations of the record sets over computed values, run at once: every record of a log,
//! the filter-search (where, first, last), the algebra of sets of one log (unite, intersect,
//! subtract, complement, within spans), cuts (below a length, after or before a record),
//! slices and positions. The engine is eager: a script narrows the base first, then filters
//! (docs/stories/record-sets.md, stage 5). An operation over a log asks the evaluation for it
//! by the document of its values (LogSources) and keeps no state of its own.
//!
//! The snapshot invariant: every number of a result is below its snapshot, which is the
//! shortest of its operands' (a record past it was not judged by all of them), and none is before
//! its first record, the latest of theirs (those before it are gone: marked). An operation takes
//! its operands with their caveats and joins them into its result (Caveated).
module log_algebra.operations;

import domain.document_id : DocumentId;
import log_algebra.caveats : Caveated, Caveats, caveatsBy;
import log_algebra.computed_records : ComputedRecords, heldBy;
import log_algebra.log_ref : LogReading, sharedReading;
import log_algebra.log_source : Direction, LogSources, noLimit;
import log_algebra.numbers : RecordNumbers, Run;
import N = log_algebra.numbers;
import log_algebra.predicate : Predicate;
import log_algebra.spans : SpanSet;
import log_algebra.table : Table;
import log_algebra.value : Number, RecordRef;
import std.typecons : Nullable;

//! @returns every record of the log `log` as the evaluation `logs` reads it: one run, the
//!   numbers not written out; marked if the head of the log is gone
//! @throws CoreException: logClosed; cancelled (LogSources.of)
Caveated!ComputedRecords all(LogSources logs, DocumentId log)
{
    const reading = logs.of(log, "all").reading;
    return Caveated!ComputedRecords(ComputedRecords.allBelow(reading, reading.snapshot), Caveats.headless(reading));
}

//! @returns the records of `base` that `p` matches, up to `limit` from its start (`forward`)
//!   or from its end (`backward`)
//! @throws CoreException: badArgument for a predicate the log can't take; logClosed for a base
//!   of another generation than the evaluation reads, or the log gone; cancelled
Caveated!ComputedRecords where(LogSources logs, const Caveated!ComputedRecords base, const Predicate p,
    size_t limit = noLimit, Direction direction = Direction.forward)
{
    return found("where", logs, base, p, limit, direction);
}

//! @returns the first `n` records of `base` that `p` matches; ditto
Caveated!ComputedRecords first(LogSources logs, const Caveated!ComputedRecords base, const Predicate p, size_t n)
{
    return found("first", logs, base, p, n, Direction.forward);
}

//! @returns the last `n` records of `base` that `p` matches; ditto
Caveated!ComputedRecords last(LogSources logs, const Caveated!ComputedRecords base, const Predicate p, size_t n)
{
    return found("last", logs, base, p, n, Direction.backward);
}

// The filter-search of the operation `op`: its errors named by it
private Caveated!ComputedRecords found(string op, LogSources logs, const Caveated!ComputedRecords base,
    const Predicate p,
    size_t limit, Direction direction)
{
    import log_algebra.predicate : compile;

    auto source = logs.of(base.value.reading.log.log, op);
    return Caveated!ComputedRecords(source.scan(base.value, compile(p, source.columns, op), limit, direction, op),
        caveatsBy(base, source.reading));
}

//! @returns the records of `a` or `b`; marked if one of theirs is gone by the reading of the other
//! @throws CoreException: badArgument for sets of different logs, logClosed for different generations
Caveated!ComputedRecords unite(const Caveated!ComputedRecords a, const Caveated!ComputedRecords b)
{
    const reading = sharedReading(a.value.reading, b.value.reading, "unite");
    return made(reading, N.unite(heldBy(a.value.numbers, reading), heldBy(b.value.numbers, reading)),
        caveatsBy(a, reading).join(caveatsBy(b, reading)));
}

//! @returns the records of both `a` and `b`; ditto
Caveated!ComputedRecords intersect(const Caveated!ComputedRecords a, const Caveated!ComputedRecords b)
{
    const reading = sharedReading(a.value.reading, b.value.reading, "intersect");
    return made(reading, N.intersect(heldBy(a.value.numbers, reading), b.value.numbers),
        caveatsBy(a, reading).join(caveatsBy(b, reading)));
}

//! @returns the records of `a` not in `b`; marked if a record of `a` is gone (one of `b` alone
//!   takes nothing from them)
Caveated!ComputedRecords subtract(const Caveated!ComputedRecords a, const Caveated!ComputedRecords b)
{
    const reading = sharedReading(a.value.reading, b.value.reading, "subtract");
    return made(reading, N.subtract(heldBy(a.value.numbers, reading), b.value.numbers),
        caveatsBy(a, reading).join(b.caveats));
}

//! @returns the records of `base` not in `a`; ditto
Caveated!ComputedRecords complement(const Caveated!ComputedRecords a, const Caveated!ComputedRecords base)
{
    return subtract(base, a);
}

//! @returns the records of `a` within the spans `spans` of its log (none if it has none there)
//! @throws CoreException (logClosed) for spans of another generation of the log
Caveated!ComputedRecords within(const Caveated!ComputedRecords a, const Caveated!SpanSet spans)
{
    import log_algebra.clock : LogClock;

    const caveats = a.caveats.join(spans.caveats);
    const log = a.value.reading.log.log;
    LogReading spansReading;
    if (!spans.value.readingOf(log, LogClock.init, spansReading)) // a set keeps no clock
        return made(a.value.reading, RecordNumbers.init, caveats);
    const reading = sharedReading(a.value.reading, spansReading, "within");
    Run[] runs;
    foreach (interval; spans.value.mergedIntervals(log))
        if (interval.first <= uint.max)
            runs ~= Run(cast(uint) interval.first, cast(uint)(interval.last < uint.max ? interval.last : uint.max));
    return made(reading, N.intersect(heldBy(a.value.numbers, reading), RecordNumbers.ofRuns(runs)),
        caveats.join(Caveats.losing(a.value, reading)));
}

//! @returns the records of `a` below `snapshot`, of a reading of that length if it had more
Caveated!ComputedRecords below(const Caveated!ComputedRecords a, size_t snapshot)
{
    LogReading reading = a.value.reading;
    if (snapshot < reading.snapshot)
        reading.snapshot = snapshot;
    return made(reading, heldBy(a.value.numbers, reading), a.caveats);
}

//! @returns the records of `a` after `record`
Caveated!ComputedRecords after(const Caveated!ComputedRecords a, uint record)
{
    return made(a.value.reading, a.value.numbers.cut(ulong(record) + 1, ulong.max), a.caveats);
}

//! @returns the records of `a` before `record`
Caveated!ComputedRecords before(const Caveated!ComputedRecords a, uint record)
{
    return made(a.value.reading, a.value.numbers.cut(0, record), a.caveats);
}

//! @returns `limit` records of `a` from its position `offset`, fewer at its end
Caveated!ComputedRecords slice(const Caveated!ComputedRecords a, size_t offset, size_t limit)
{
    const numbers = a.value.numbers;
    const length = numbers.length;
    if (offset >= length || limit == 0)
        return made(a.value.reading, RecordNumbers.init, a.caveats);
    const end = limit < length - offset ? offset + limit : length;
    return made(a.value.reading, numbers.cut(numbers.at(offset), ulong(numbers.at(end - 1)) + 1), a.caveats);
}

//! @returns the records of `a` numbered `from` to `to`, both included
Caveated!ComputedRecords numbers(const Caveated!ComputedRecords a, uint from, uint to)
{
    return made(a.value.reading, a.value.numbers.cut(from, ulong(to) + 1), a.caveats);
}

//! @returns the record of `a` at the position `k`; none past its end (the size of a set is of
//!   the data, not of the program: no error)
Caveated!(Nullable!RecordRef) at(const Caveated!ComputedRecords a, size_t k)
{
    Nullable!RecordRef record;
    if (k < a.value.numbers.length)
        record = RecordRef(a.value.reading.log, a.value.numbers.at(k));
    return Caveated!(Nullable!RecordRef)(record, a.caveats);
}

//! @returns the position of `record` in `a`; none if it is not one of its records
Caveated!(Nullable!Number) rank(const Caveated!ComputedRecords a, uint record)
{
    Nullable!Number position;
    size_t found;
    if (a.value.numbers.rank(record, found))
        position = Number(cast(long) found);
    return Caveated!(Nullable!Number)(position, a.caveats);
}

//! @returns `stored`, a set kept from an earlier evaluation, as the evaluation `logs` reads its log
//!   now: cut to the records the log still has (marked if its head went), undecided if the log may
//!   have grown past it (a stream, a log still loading when it was found)
//!   whatever its clock now (a zone given since: its numbers hold, its times are read by the log's now)
//! @throws CoreException: logClosed for a log no longer there or read anew since (its numbers
//!   no longer hold), named by `where`; cancelled (LogSources.of)
Caveated!ComputedRecords rebound(LogSources logs, const Caveated!ComputedRecords stored, string where)
{
    import log_algebra.core_error : logClosed;
    import log_algebra.log_ref : mayGrow;

    const kept = stored.value.reading;
    const now = logs.of(kept.log.log, where).reading;
    if (kept.log.generation != now.log.generation)
        throw logClosed(where, "the log was read anew since the value was kept: its numbers no longer hold",
            "find the records again");
    const reading = sharedReading(kept, now, where);
    auto caveats = caveatsBy(stored, reading);
    if (mayGrow(kept, now))
        caveats.undecided = true;
    return made(reading, heldBy(stored.value.numbers, reading), caveats);
}

//! @returns `stored`, a table kept from an earlier evaluation, as the evaluation `logs` reads its
//!   logs now: the set of each cell rebound (above), their caveats joined; a table of no field of
//!   sets as it was, no log asked
//! @throws CoreException: as rebound of a set, named by `where`
Caveated!Table rebound(LogSources logs, const Caveated!Table stored, string where)
{
    import log_algebra.table : withSets;

    Caveats caveats = stored.caveats;
    const table = withSets(stored.value, (ref const ComputedRecords set) {
        auto again = rebound(logs, Caveated!ComputedRecords(set, stored.caveats), where);
        caveats = caveats.join(again.caveats);
        return again.value;
    });
    return Caveated!Table(table, caveats);
}

//! @returns `stored`, spans kept from an earlier evaluation, as the evaluation `logs` reads their
//!   logs now: the same spans (their times are their logs' own: a clock given since changes none),
//!   undecided if a log may have grown past them (an unclosed block may close, a run go on),
//!   marked for a log whose records of a span are gone from its head; the operations cut what is
//!   gone (starts, within, durations)
//! @throws CoreException: logClosed for a log no longer there or read anew since (the numbers of
//!   its spans no longer hold), named by `where`; cancelled (LogSources.of)
Caveated!SpanSet rebound(LogSources logs, const Caveated!SpanSet stored, string where)
{
    import log_algebra.core_error : logClosed;
    import log_algebra.log_ref : LogReading, mayGrow;

    Caveats caveats = stored.caveats;
    LogReading[] readings;
    foreach (ref kept; stored.value.readings)
    {
        const now = logs.of(kept.log.log, where).reading;
        if (kept.log.generation != now.log.generation)
            throw logClosed(where, "the log was read anew since the spans were kept: their numbers no longer hold",
                "find the spans again");
        const reading = sharedReading(kept, now, where);
        readings ~= reading;
        if (mayGrow(kept, now))
            caveats.undecided = true;
        foreach (ref span; stored.value.ofLog(kept.log.log).spans)
            if (span.records.first < reading.first)
            {
                caveats = caveats.join(Caveats(null, false, [kept.log.log]));
                break;
            }
    }
    return Caveated!SpanSet(SpanSet.of(stored.value.spans, readings, stored.value.key), caveats);
}

//! @returns `stored`, a record kept from an earlier evaluation, as the evaluation `logs` reads its
//!   log now: the same record, or none if it is gone from the head of the log (marked). A record
//!   is no time and no count: the clock and the length of the log don't change it
//! @throws CoreException: logClosed for a log no longer there or read anew since, named by
//!   `where`; cancelled (LogSources.of)
Caveated!(Nullable!RecordRef) reboundRecord(LogSources logs, const Caveated!RecordRef stored, string where)
{
    import log_algebra.core_error : logClosed;

    const kept = stored.value;
    const now = logs.of(kept.log.log, where).reading;
    if (kept.log.generation != now.log.generation)
        throw logClosed(where, "the log was read anew since the record was kept: its number no longer holds",
            "find the record again");
    Nullable!RecordRef record;
    Caveats caveats = stored.caveats;
    if (kept.record < now.first)
        caveats = caveats.join(Caveats(null, false, [kept.log.log]));
    else
        record = kept;
    return Caveated!(Nullable!RecordRef)(record, caveats);
}

// A set of `numbers` of the reading `reading` with the caveats `caveats`
private Caveated!ComputedRecords made(in LogReading reading, RecordNumbers numbers, const Caveats caveats)
{
    return Caveated!ComputedRecords(ComputedRecords(reading, numbers), caveats);
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.key : Key;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.caveats : Caveats;
    import log_algebra.spans : Span;
    import utils.interval_set : Interval;

    private Caveated!ComputedRecords set(size_t snapshot, immutable(uint)[] numbers...)
    {
        return bare(ComputedRecords(LogReading(LogRef(DocumentId(1), 1), snapshot), RecordNumbers.of(numbers.dup)));
    }

    // `value` without caveats
    private Caveated!T bare(T)(T value)
    {
        return Caveated!T(value);
    }

    private CoreErrorKind errorOf(T)(lazy T action)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        return e.error.kind;
    }
}

@("unite, intersect, subtract, complement: sets of one log, every number below the shorter snapshot")
unittest
{
    const a = set(100, 1, 2, 3, 50), b = set(100, 2, 3, 4);
    assert(unite(a, b).value.numbers.array == [1, 2, 3, 4, 50] && unite(a, b).value.reading.snapshot == 100);
    assert(intersect(a, b).value.numbers.array == [2, 3]);
    assert(subtract(a, b).value.numbers.array == [1, 50]);
    assert(complement(b, a).value.numbers.array == [1, 50]);

    const early = set(10, 2, 5), base = set(100, 1, 2, 5, 9, 20, 60);
    const rest = complement(early, base);
    assert(rest.value.reading.snapshot == 10, "the shorter snapshot");
    assert(rest.value.numbers.array == [1, 9], "nothing past it: it wasn't judged");
    assert(unite(early, base).value.numbers.array == [1, 2, 5, 9]);
}

@("unite: sets of different logs are a wrong argument, of different generations a log closed")
unittest
{
    const a = set(10, 1);
    const other = bare(ComputedRecords(LogReading(LogRef(DocumentId(2), 1), 10), RecordNumbers.of([1])));
    const anew = bare(ComputedRecords(LogReading(LogRef(DocumentId(1), 2), 10), RecordNumbers.of([1])));
    assert(errorOf(unite(a, other)) == CoreErrorKind.badArgument);
    assert(errorOf(intersect(a, anew)) == CoreErrorKind.logClosed);
}

@("within: the records of a set within the spans of its log, nested spans joined")
unittest
{
    const a = set(100, 1, 5, 6, 12, 20, 31, 70);
    const reading = LogReading(LogRef(DocumentId(1), 1), 40);
    const spans = bare(SpanSet.of([Span(DocumentId(1), Interval(5, 12)), Span(DocumentId(1), Interval(6, 7)),
        Span(DocumentId(1), Interval(30, 35)), Span(DocumentId(2), Interval(0, 100))],
        [reading, LogReading(LogRef(DocumentId(2), 1), 200)], Key.none));
    const inside = within(a, spans);
    assert(inside.value.numbers.array == [5, 6, 12, 31]);
    assert(inside.value.reading.snapshot == 40, "the shorter snapshot");
    const elsewhere = bare(SpanSet.of([Span(DocumentId(2), Interval(0, 100))],
        [LogReading(LogRef(DocumentId(2), 1), 200)], Key.none));
    assert(within(a, elsewhere).value.numbers.empty, "no spans of its log");
    const anew = bare(SpanSet.of([Span(DocumentId(1), Interval(0, 9))], [LogReading(LogRef(DocumentId(1), 2), 40)],
        Key.none));
    assert(errorOf(within(a, anew)) == CoreErrorKind.logClosed);
}

@("caveats: joined by the operations of sets and within, kept by cuts, slices, at and rank")
unittest
{
    auto a = set(100, 1, 2, 3, 50), b = set(100, 2, 3, 4);
    a.caveats = Caveats([DocumentId(2)]);
    b.caveats = Caveats([DocumentId(3)], true);
    const both = Caveats([DocumentId(2), DocumentId(3)], true);
    assert(unite(a, b).caveats == both && intersect(a, b).caveats == both && subtract(a, b).caveats == both);
    assert(complement(b, a).caveats == both);
    foreach (cut; [below(a, 10), after(a, 1), before(a, 9), slice(a, 1, 2), numbers(a, 0, 5)])
        assert(cut.caveats == a.caveats);
    assert(at(a, 0).caveats == a.caveats && at(a, 9).caveats == a.caveats && rank(a, 7).caveats == a.caveats);
    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    const spans = Caveated!SpanSet(SpanSet.of([Span(DocumentId(1), Interval(0, 9))], [reading], Key.none),
        Caveats([DocumentId(5)]));
    assert(within(a, spans).caveats == Caveats([DocumentId(2), DocumentId(5)]));
}

@("within: spans found by another clock of their log still hold: their times are their log's own")
unittest
{
    import log_algebra.clock : LogClock;
    import log_core.log_message : TimeKind;

    const a = set(100, 1, 5, 6);
    LogReading byOther = LogReading(LogRef(DocumentId(1), 1), 100, LogClock(TimeKind.Local, 5, true));
    const spans = bare(SpanSet.of([Span(DocumentId(1), Interval(5, 6))], [byOther], Key.none));
    const inside = within(a, spans);
    assert(inside.value.numbers.array == [5, 6] && inside.value.reading.clock == a.value.reading.clock);
}

@("below, after, before: the records of a set cut, written out or as runs alike")
unittest
{
    const written = set(100, 2, 3, 4, 10, 11, 12);
    const runs = bare(ComputedRecords(written.value.reading, RecordNumbers.ofRuns([Run(2, 4), Run(10, 12)])));
    foreach (a; [written, runs])
    {
        assert(below(a, 11).value.numbers.array == [2, 3, 4, 10] && below(a, 11).value.reading.snapshot == 11);
        assert(below(a, 500).value.reading.snapshot == 100, "not longer than its own");
        assert(after(a, 3).value.numbers.array == [4, 10, 11, 12] && after(a, 4).value.numbers.array == [10, 11, 12]);
        assert(before(a, 10).value.numbers.array == [2, 3, 4] && before(a, 2).value.numbers.empty
            && after(a, 12).value.numbers.empty);
        assert(slice(a, 2, 2).value.numbers.array == [4, 10] && slice(a, 5, 9).value.numbers.array == [12]);
        assert(numbers(a, 3, 10).value.numbers.array == [3, 4, 10]);
        assert(numbers(a, 11, uint.max).value.numbers.array == [11, 12], "to the last number");
    }
}

@("complement, within: over every record as one run, nothing written out but the result")
unittest
{
    const everything = bare(ComputedRecords(set(100).value.reading, RecordNumbers.ofRuns([Run(0, 99)])));
    const rest = complement(set(100, 5, 50), everything);
    assert(rest.value.numbers.byRuns && rest.value.numbers.length == 98);
    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    const spans = bare(SpanSet.of([Span(DocumentId(1), Interval(10, 19)), Span(DocumentId(1), Interval(40, 44))],
        [reading], Key.none));
    const inside = within(everything, spans);
    assert(inside.value.numbers.byRuns
        && inside.value.numbers.array == RecordNumbers.ofRuns([Run(10, 19), Run(40, 44)]).array);
}

@("slice, numbers, at, rank: by position and by record number, at the edges")
unittest
{
    const a = set(100, 3, 5, 8, 13, 21);
    assert(slice(a, 1, 2).value.numbers.array == [5, 8]);
    assert(slice(a, 4, 10).value.numbers.array == [21], "fewer at the end");
    assert(slice(a, 5, 1).value.numbers.empty && slice(a, 9, 1).value.numbers.empty);
    assert(slice(a, 1, 2).value.reading == a.value.reading);
    assert(numbers(a, 5, 13).value.numbers.array == [5, 8, 13]);
    assert(numbers(a, 6, 7).value.numbers.empty && numbers(a, 22, 30).value.numbers.empty);
    assert(at(a, 0).value.get == RecordRef(a.value.reading.log, 3) && at(a, 4).value.get.record == 21);
    assert(at(a, 5).value.isNull, "past its end: no value, no error (the size of a set is of the data)");
    assert(rank(a, 13).value.get == Number(3));
    assert(rank(a, 14).value.isNull, "a record not in it: no value, no error");
}

@("where, first, last: the records a predicate matches, over every record or a base")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    auto t = TestEvaluation([DocumentId(1): storeOf(50)]);
    auto logs = t.evaluation;
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const everyRecord = all(logs, DocumentId(1));
    assert(everyRecord.value.numbers.length == 50 && everyRecord.value.numbers.byRuns);
    assert(everyRecord.value.reading == LogReading(LogRef(DocumentId(1), 1), 50));
    assert(where(logs, everyRecord, sevens).value.numbers.array == [0, 7, 14, 21, 28, 35, 42, 49]);
    assert(first(logs, everyRecord, sevens, 2).value.numbers.array == [0, 7]);
    assert(last(logs, everyRecord, sevens, 2).value.numbers.array == [42, 49]);
    assert(first(logs, after(everyRecord, 10), sevens, 1).value.numbers.array == [14],
        "after a record: a cut of the base");
    assert(last(logs, before(everyRecord, 40), sevens, 1).value.numbers.array == [35]);
    assert(errorOf(where(logs, everyRecord, Predicate.condition("nope", Check.Equals, ModelValue("x"))))
        == CoreErrorKind.badArgument);
}

// A guard: LeasedLog.scan cut its base before this stage; the test holds the order
// "narrow the base, then filter" an eager engine relies on
@("where: over a base narrowed first, only the records of the base are scanned")
unittest
{
    import domain.index.match_scan : scanBlockLength;
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    auto t = TestEvaluation([DocumentId(1): storeOf(4 * scanBlockLength)]);
    const everyRecord = all(t.evaluation, DocumentId(1));
    const spans = bare(SpanSet.of([Span(DocumentId(1), Interval(100, 129)), Span(DocumentId(1), Interval(3000, 3009))],
        [everyRecord.value.reading], Key.none));
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const found = where(t.evaluation, within(everyRecord, spans), sevens);
    assert(found.value.numbers.array == [105, 112, 119, 126, 3003], "the records of the spans only");
    assert(t.progress.positions == 40, "the records of the base, not of the log");
}

@("first: a base of another generation than the evaluation reads is of a log closed, named by the operation")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import std.exception : collectException;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const base = all(early.evaluation, DocumentId(1)); // a value kept from an earlier evaluation
    auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
    later.logs.readAnew(DocumentId(1));
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    auto e = collectException!CoreException(first(later.evaluation, base, sevens, 1));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "first", e.error.where);
    assert(all(later.evaluation, DocumentId(1)).value.reading.log.generation == 2);
}

@("CoreError.where: the operation of the script for where, first and last")
unittest
{
    import domain.index.test_store : numberedLines, storeOf, TestSource;
    import log_algebra.evaluation : TestEvaluation;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import std.exception : collectException;

    auto source = new TestSource(numberedLines(0, 20));
    auto t = TestEvaluation([DocumentId(1): storeOf(source)]);
    const everyRecord = all(t.evaluation, DocumentId(1));
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const nope = Predicate.condition("nope", Check.Equals, ModelValue("x"));
    auto e = collectException!CoreException(first(t.evaluation, everyRecord, nope, 1));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "first", e.error.where);
    e = collectException!CoreException(last(t.evaluation, everyRecord, nope, 1));
    assert(e !is null && e.error.where == "last", e.error.where);
    source.lose();
    e = collectException!CoreException(last(t.evaluation, everyRecord, sevens, 1));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "last", e.error.where);
    e = collectException!CoreException(where(t.evaluation, everyRecord, sevens));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == "where", e.error.where);
}

@("where, first, last: the caveats of the base go on to what they find")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    auto t = TestEvaluation([DocumentId(1): storeOf(20)]);
    auto base = all(t.evaluation, DocumentId(1));
    base.caveats = Caveats([DocumentId(1), DocumentId(4)], true);
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    assert(where(t.evaluation, base, sevens).caveats == base.caveats);
    assert(first(t.evaluation, base, sevens, 1).caveats == base.caveats);
    assert(last(t.evaluation, base, sevens, 1).caveats == base.caveats);
}

version (unittest)
{
    // The set `numbers` of a reading of 100 records, those before `first` gone
    private Caveated!ComputedRecords setFrom(size_t first, immutable(uint)[] numbers...)
    {
        auto made = set(100, numbers);
        made.value.reading.first = first;
        return made;
    }
}

@("unite, intersect, subtract, within, below: no record before the later first one; marked if one was lost")
unittest
{
    const old = setFrom(0, 3, 12, 20), now = setFrom(10, 12, 30);
    static immutable log = [DocumentId(1)];
    const both = unite(old, now);
    assert(both.value.numbers.array == [12, 20, 30] && both.value.reading.first == 10);
    assert(both.caveats.trimmed == log && unite(now, old).caveats.trimmed == log);
    assert(intersect(old, now).value.numbers.array == [12] && intersect(old, now).caveats.trimmed == log);
    assert(subtract(old, now).value.numbers.array == [20] && subtract(old, now).caveats.trimmed == log);
    assert(subtract(now, old).value.numbers.array == [30]);
    assert(subtract(now, old).caveats.empty, "what the other set lost takes nothing of this one");
    assert(unite(setFrom(0, 15), now).caveats.empty, "each record is there");

    LogReading reading = LogReading(LogRef(DocumentId(1), 1), 100);
    reading.first = 10;
    const spans = bare(SpanSet.of([Span(DocumentId(1), Interval(0, 15))], [reading], Key.none));
    assert(within(old, spans).value.numbers.array == [12] && within(old, spans).caveats.trimmed == log);
    assert(below(now, 20).value.numbers.array == [12] && below(now, 20).value.reading.first == 10);
}

@("all, where: a log whose head went is read from its first record left, marked; so is a set made before")
unittest
{
    import domain.index.test_store : numberedLines, ringStore;
    import log_algebra.evaluation : TestEvaluation;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    const one = DocumentId(1);
    auto store = ringStore(numberedLines(0, 30));
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    Caveated!ComputedRecords old, kept;
    {
        auto early = TestEvaluation([one: store]);
        old = all(early.evaluation, one);
        kept = numbers(old, 10, 20);
        assert(old.caveats.empty);
    }
    store.trim(store.records.offsetOf(10));
    auto later = TestEvaluation([one: store]);
    const now = all(later.evaluation, one);
    assert(now.value.numbers.length == 20 && now.value.numbers.at(0) == 10 && now.caveats.trimmed == [one]);
    const found = where(later.evaluation, old, sevens);
    assert(found.value.numbers.array == [14, 21, 28] && found.caveats.trimmed == [one]);
    assert(where(later.evaluation, kept, sevens).caveats.empty, "each record of the base is there");
}

@("rebound: a set kept from an earlier evaluation is read from the log of this one, as whole as it was")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.aggregates : count;
    import log_algebra.evaluation : TestEvaluation;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const kept = where(early.evaluation, all(early.evaluation, DocumentId(1)), sevens);
    auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
    const again = rebound(later.evaluation, kept, "saved");
    assert(again.value.numbers.array == [0, 7, 14] && again.value.reading.snapshot == 20 && again.caveats.empty);
    assert(later.logs.opened.get(DocumentId(1), 0) == 1, "the log is asked of this evaluation: its lease, its generation");
    assert(count(again).value.value == 3);
}

@("rebound: spans kept are read by the log of this evaluation: undecided if it may have grown, marked if records are gone")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.key : Key;
    import log_algebra.log_ref : LogReading;
    import log_algebra.spans : Span;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const reading = early.evaluation.of(DocumentId(1), "x").reading;
    const kept = Caveated!SpanSet(SpanSet.of([Span(DocumentId(1), Interval(2, 5)), Span(DocumentId(1), Interval(9, 9))],
        [reading], Key.byColumns(["payload"])), Caveats.init);
    auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
    const again = rebound(later.evaluation, kept, "saved");
    assert(again.value.spans == kept.value.spans && again.value.key.columns == ["payload"] && again.caveats.empty);
    assert(later.logs.opened.get(DocumentId(1), 0) == 1, "the log is asked of this evaluation");
    auto anew = TestEvaluation([DocumentId(1): storeOf(20)]);
    anew.logs.readAnew(DocumentId(1));
    assert(errorOf(rebound(anew.evaluation, kept, "saved")) == CoreErrorKind.logClosed, "read anew since");
    LogReading shorter = reading;
    shorter.snapshot = 10; // kept when the log had 10 records
    const early10 = Caveated!SpanSet(SpanSet.of([Span(DocumentId(1), Interval(2, 5))], [shorter], Key.none),
        Caveats.init);
    assert(rebound(later.evaluation, early10, "saved").caveats.undecided, "a log grown past them");
}

@("rebound: spans kept of a stream whose head went since are marked: their records are gone")
unittest
{
    import domain.index.test_store : trimmedCanStore;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.key : Key;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.spans : Span;

    auto later = TestEvaluation([DocumentId(1): trimmedCanStore([1, 2, 3, 4, 5], 2)]);
    const now = later.evaluation.of(DocumentId(1), "x").reading;
    LogReading before = now;
    before.first = 0;
    const kept = Caveated!SpanSet(SpanSet.of([Span(DocumentId(1), Interval(0, 3))], [before], Key.none),
        Caveats.init);
    assert(rebound(later.evaluation, kept, "saved").caveats.trimmed == [DocumentId(1)]);
}

@("unite, intersect, subtract: of sets found before and after the log was read by another clock, either way round")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.clock : LogClock;
    import log_algebra.evaluation : TestEvaluation;

    auto t = TestEvaluation([DocumentId(1): storeOf(20)]);
    const before = all(t.evaluation, DocumentId(1));
    t.evaluation.of(DocumentId(1), "x").reclock(LogClock.zoned(60));
    const after = all(t.evaluation, DocumentId(1));
    assert(unite(before, after).value == unite(after, before).value, "the same set whatever the order");
    assert(intersect(before, after).value.numbers.length == 20 && subtract(before, after).value.numbers.length == 0);
    assert(unite(before, after).value.reading.clock == LogClock.init, "a set keeps no clock");
}

@("rebound: a table kept is read from the log of this evaluation: its sets rebound, its values as they were")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.aggregates : groupBy;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.grouping : Grouping;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import std.sumtype : match;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const kept = groupBy(early.evaluation, where(early.evaluation, all(early.evaluation, DocumentId(1)),
        Predicate.condition("payload", Check.Contains, ModelValue("seven"))), Grouping.byColumns(["payload"]));
    auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
    const again = rebound(later.evaluation, kept, "saved");
    assert(again.caveats.empty && again.value.rowCount == kept.value.rowCount);
    foreach (i; 0 .. again.value.rowCount)
        assert(again.value.cell(i, 2).match!((const ComputedRecords r) => r.numbers == kept.value.cell(i, 2)
            .match!((const ComputedRecords k) => k.numbers, _ => RecordNumbers.init), _ => false));
    assert(later.logs.opened.get(DocumentId(1), 0) >= 1, "the log is asked of this evaluation");
    auto anew = TestEvaluation([DocumentId(1): storeOf(20)]);
    anew.logs.readAnew(DocumentId(1));
    assert(errorOf(rebound(anew.evaluation, kept, "saved")) == CoreErrorKind.logClosed, "read anew since");
    auto none = TestEvaluation([DocumentId(2): storeOf(1)]);
    const values = Caveated!Table(Table.init, Caveats.init);
    assert(rebound(none.evaluation, values, "saved").value == Table.init, "a table of values is of no log");
}

@("rebound: a set kept by another clock of its log is read by its clock now: its numbers hold")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.clock : LogClock;
    import log_algebra.evaluation : TestEvaluation;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const kept = all(early.evaluation, DocumentId(1));
    auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
    later.logs.clocks[DocumentId(1)] = LogClock.zoned(60);
    const again = rebound(later.evaluation, kept, "saved");
    assert(again.value.numbers.length == 20 && again.caveats.empty);
    assert(again.value.reading.clock == LogClock.init, "a set keeps no clock: times are read by the log's now");
}

@("rebound: the log read anew since, or gone, is a log closed named by the operation")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const kept = all(early.evaluation, DocumentId(1));
    {
        auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
        later.logs.readAnew(DocumentId(1));
        assert(errorOf(rebound(later.evaluation, kept, "saved")) == CoreErrorKind.logClosed);
    }
    auto none = TestEvaluation([DocumentId(2): storeOf(20)]);
    assert(errorOf(rebound(none.evaluation, kept, "saved")) == CoreErrorKind.logClosed);
    import std.exception : collectException;

    auto e = collectException!CoreException(rebound(none.evaluation, kept, "saved"));
    assert(e !is null && e.error.where == "saved");
    auto anew = TestEvaluation([DocumentId(1): storeOf(20)]);
    anew.logs.readAnew(DocumentId(1));
    e = collectException!CoreException(rebound(anew.evaluation, kept, "saved"));
    assert(e !is null && e.error.where == "saved" && e.error.hint.length, "it says what to do");
}

@("rebound: a log that lost its head since: the records before it are gone, and marked")
unittest
{
    import domain.index.test_store : trimmedCanStore;
    import log_algebra.evaluation : TestEvaluation;

    auto early = TestEvaluation([DocumentId(2): trimmedCanStore([0, 1, 2, 3], 2)]);
    auto reading = early.evaluation.of(DocumentId(2), "x").reading; // as it was before its head went
    reading.first = 0;
    const kept = bare(ComputedRecords(reading, RecordNumbers.of([0, 1, 2, 3])));
    auto later = TestEvaluation([DocumentId(2): trimmedCanStore([0, 1, 2, 3], 2)]);
    const again = rebound(later.evaluation, kept, "saved");
    assert(again.value.numbers.array == [2, 3] && again.value.reading.first == 2, "no record gone is kept");
    assert(again.caveats.trimmed == [DocumentId(2)]);
}

@("rebound: a table of a log that lost its head since: the records of its sets before it gone, marked")
unittest
{
    import domain.index.test_store : trimmedCanStore;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;
    import std.sumtype : match;

    auto early = TestEvaluation([DocumentId(2): trimmedCanStore([0, 1, 2, 3], 2)]);
    auto reading = early.evaluation.of(DocumentId(2), "x").reading; // as it was before its head went
    reading.first = 0;
    auto builder = TableBuilder([Field("key", CellType.text), Field("records", CellType.records)]);
    builder.addRow([Cell("gone"), Cell(ComputedRecords(reading, RecordNumbers.of([0, 1])))]);
    builder.addRow([Cell("half"), Cell(ComputedRecords(reading, RecordNumbers.of([1, 3])))]);
    auto later = TestEvaluation([DocumentId(2): trimmedCanStore([0, 1, 2, 3], 2)]);
    const again = rebound(later.evaluation, Caveated!Table(builder.build(), Caveats.init), "saved");
    immutable(uint)[] numbersAt(size_t row)
    {
        return again.value.cell(row, 1).match!((const ComputedRecords r) => r.numbers.array.idup,
            _ => (immutable(uint)[]).init);
    }
    assert(numbersAt(0) == [] && numbersAt(1) == [3], "no record gone is kept");
    assert(again.caveats.trimmed == [DocumentId(2)], "marked once");
}

@("rebound: a set found of a log shorter than it is now is undecided: records past it were not judged")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;

    const kept = bare(ComputedRecords(LogReading(LogRef(DocumentId(1), 1), 10), RecordNumbers.of([3, 7])));
    auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
    const again = rebound(later.evaluation, kept, "saved");
    assert(again.value.numbers.array == [3, 7] && again.value.reading.snapshot == 10, "as it was found");
    assert(again.caveats.undecided);
    const decided = bare(ComputedRecords(LogReading(LogRef(DocumentId(1), 1), 20), RecordNumbers.of([3, 7])));
    assert(!rebound(later.evaluation, decided, "saved").caveats.undecided, "the whole log was judged");
}

@("reboundRecord: a record kept is the same record of the log now, its caveats kept; its clock not asked")
unittest
{
    import domain.index.test_store : storeOf;
    import log_algebra.clock : LogClock;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.log_ref : LogRef;
    import log_core.log_message : TimeKind;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const kept = at(all(early.evaluation, DocumentId(1)), 7);
    auto later = TestEvaluation([DocumentId(1): storeOf(20)]);
    later.logs.clocks[DocumentId(1)] = LogClock(TimeKind.Absolute, 5, true);
    const again = reboundRecord(later.evaluation, Caveated!RecordRef(kept.value.get, Caveats(null, true)), "saved");
    assert(again.value.get.record == 7 && again.value.get.log == kept.value.get.log);
    assert(again.caveats.undecided, "the caveats it was kept with");
    assert(later.logs.opened.get(DocumentId(1), 0) == 1, "the log is asked of this evaluation");
}

@("reboundRecord: the log read anew or gone is a log closed; a record gone from the head is none, marked")
unittest
{
    import domain.index.test_store : storeOf, trimmedCanStore;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.log_ref : LogRef;

    auto early = TestEvaluation([DocumentId(1): storeOf(20)]);
    const kept = Caveated!RecordRef(at(all(early.evaluation, DocumentId(1)), 3).value.get);
    auto anew = TestEvaluation([DocumentId(1): storeOf(20)]);
    anew.logs.readAnew(DocumentId(1));
    assert(errorOf(reboundRecord(anew.evaluation, kept, "saved")) == CoreErrorKind.logClosed);
    auto none = TestEvaluation([DocumentId(2): storeOf(20)]);
    assert(errorOf(reboundRecord(none.evaluation, kept, "saved")) == CoreErrorKind.logClosed);

    auto ring = TestEvaluation([DocumentId(2): trimmedCanStore([0, 1, 2, 3], 2)]);
    const log = ring.evaluation.of(DocumentId(2), "x").reading.log;
    const gone = reboundRecord(ring.evaluation, Caveated!RecordRef(RecordRef(log, 1)), "saved");
    assert(gone.value.isNull && gone.caveats.trimmed == [DocumentId(2)]);
    const left = reboundRecord(ring.evaluation, Caveated!RecordRef(RecordRef(log, 2)), "saved");
    assert(!left.value.isNull && left.value.get.record == 2 && left.caveats.empty);
}
