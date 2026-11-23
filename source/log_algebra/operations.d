//! The operations of the record sets over computed values, run at once: every record of a log,
//! the filter-search (where, first, last), the algebra of sets of one log (unite, intersect,
//! subtract, complement, within spans), cuts (below a length, after or before a record),
//! slices and positions. The engine is eager: a script narrows the base first, then filters
//! (docs/stories/record-sets.md, stage 5). An operation over a log asks the evaluation for it
//! by the document of its values (LogSources) and keeps no state of its own.
//!
//! The snapshot invariant: every number of a result is below its snapshot, which is the
//! shortest of its operands' (a record past it was not judged by all of them).
module log_algebra.operations;

import domain.document_id : DocumentId;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading, sharedReading;
import log_algebra.log_source : Direction, LogSources, noLimit;
import log_algebra.numbers : RecordNumbers, Run;
import N = log_algebra.numbers;
import log_algebra.predicate : Predicate;
import log_algebra.spans : SpanSet;

//! @returns every record of the log `log` as the evaluation `logs` reads it: one run, the
//!   numbers not written out
//! @throws CoreException: logClosed; cancelled (LogSources.of)
ComputedRecords all(LogSources logs, DocumentId log)
{
    const reading = logs.of(log, "all").reading;
    const runs = reading.snapshot == 0 ? null : [Run(0, cast(uint)(reading.snapshot - 1))];
    return ComputedRecords(reading, RecordNumbers.ofRuns(runs));
}

//! @returns the records of `base` that `p` matches, up to `limit` from its start (`forward`)
//!   or from its end (`backward`)
//! @throws CoreException: badArgument for a predicate the log can't take; logClosed for a base
//!   of another generation than the evaluation reads, or the log gone; cancelled
ComputedRecords where(LogSources logs, const ComputedRecords base, const Predicate p, size_t limit = noLimit,
    Direction direction = Direction.forward)
{
    return found("where", logs, base, p, limit, direction);
}

//! @returns the first `n` records of `base` that `p` matches; ditto
ComputedRecords first(LogSources logs, const ComputedRecords base, const Predicate p, size_t n)
{
    return found("first", logs, base, p, n, Direction.forward);
}

//! @returns the last `n` records of `base` that `p` matches; ditto
ComputedRecords last(LogSources logs, const ComputedRecords base, const Predicate p, size_t n)
{
    return found("last", logs, base, p, n, Direction.backward);
}

// The filter-search of the operation `op`: its errors named by it
private ComputedRecords found(string op, LogSources logs, const ComputedRecords base, const Predicate p,
    size_t limit, Direction direction)
{
    import log_algebra.predicate : compile;

    auto source = logs.of(base.reading.log.log, op);
    return source.scan(base, compile(p, source.columns, op), limit, direction, op);
}

//! @returns the records of `a` or `b`
//! @throws CoreException: badArgument for sets of different logs, logClosed for different generations
ComputedRecords unite(const ComputedRecords a, const ComputedRecords b)
{
    const reading = sharedReading(a.reading, b.reading, "unite");
    return ComputedRecords(reading, N.unite(belowOf(a.numbers, reading), belowOf(b.numbers, reading)),
        a.caveats.join(b.caveats));
}

//! @returns the records of both `a` and `b`; ditto
ComputedRecords intersect(const ComputedRecords a, const ComputedRecords b)
{
    const reading = sharedReading(a.reading, b.reading, "intersect");
    return ComputedRecords(reading, N.intersect(belowOf(a.numbers, reading), b.numbers), a.caveats.join(b.caveats));
}

//! @returns the records of `a` not in `b`; ditto
ComputedRecords subtract(const ComputedRecords a, const ComputedRecords b)
{
    const reading = sharedReading(a.reading, b.reading, "subtract");
    return ComputedRecords(reading, N.subtract(belowOf(a.numbers, reading), b.numbers), a.caveats.join(b.caveats));
}

//! @returns the records of `base` not in `a`; ditto
ComputedRecords complement(const ComputedRecords a, const ComputedRecords base)
{
    return subtract(base, a);
}

//! @returns the records of `a` within the spans `spans` of its log (none if it has none there)
//! @throws CoreException (logClosed) for spans of another generation of the log
ComputedRecords within(const ComputedRecords a, const SpanSet spans)
{
    LogReading spansReading;
    if (!spans.readingOf(a.reading.log.log, spansReading))
        return ComputedRecords(a.reading, RecordNumbers.init, a.caveats.join(spans.caveats));
    spansReading.clock = a.reading.clock; // the times of spans are their log's own: no clock to agree on
    const reading = sharedReading(a.reading, spansReading, "within");
    Run[] runs;
    foreach (interval; spans.mergedIntervals(a.reading.log.log))
        if (interval.first <= uint.max)
            runs ~= Run(cast(uint) interval.first, cast(uint)(interval.last < uint.max ? interval.last : uint.max));
    return ComputedRecords(reading, N.intersect(belowOf(a.numbers, reading), RecordNumbers.ofRuns(runs)),
        a.caveats.join(spans.caveats));
}

//! @returns the records of `a` below `snapshot`, of a reading of that length if it had more
ComputedRecords below(const ComputedRecords a, size_t snapshot)
{
    LogReading reading = a.reading;
    if (snapshot < reading.snapshot)
        reading.snapshot = snapshot;
    return ComputedRecords(reading, belowOf(a.numbers, reading), a.caveats);
}

//! @returns the records of `a` after `record`
ComputedRecords after(const ComputedRecords a, uint record)
{
    return ComputedRecords(a.reading, a.numbers.cut(ulong(record) + 1, ulong.max), a.caveats);
}

//! @returns the records of `a` before `record`
ComputedRecords before(const ComputedRecords a, uint record)
{
    return ComputedRecords(a.reading, a.numbers.cut(0, record), a.caveats);
}

//! @returns `limit` records of `a` from its position `offset`, fewer at its end
ComputedRecords slice(const ComputedRecords a, size_t offset, size_t limit)
{
    const length = a.numbers.length;
    if (offset >= length || limit == 0)
        return ComputedRecords(a.reading, RecordNumbers.init, a.caveats);
    const end = limit < length - offset ? offset + limit : length;
    return ComputedRecords(a.reading, a.numbers.cut(a.numbers.at(offset), ulong(a.numbers.at(end - 1)) + 1), a.caveats);
}

//! @returns the records of `a` numbered `from` to `to`, both included
ComputedRecords numbers(const ComputedRecords a, uint from, uint to)
{
    return ComputedRecords(a.reading, a.numbers.cut(from, ulong(to) + 1), a.caveats);
}

//! @returns the record of `a` at the position `k`
//! @throws CoreException (badArgument) past its end
uint at(const ComputedRecords a, size_t k)
{
    import log_algebra.core_error : badArgument;
    import std.format : format;

    if (k >= a.numbers.length)
        throw badArgument("at", format!"position %s of a set of %s records"(k, a.numbers.length),
            "a position is from 0 to the count of the set less one");
    return a.numbers.at(k);
}

//! @returns true and the position of `record` in `a` in `position` if it is one of its records
bool rank(const ComputedRecords a, uint record, out size_t position)
{
    return a.numbers.rank(record, position);
}

// The numbers of `numbers` below the snapshot of `reading`
private RecordNumbers belowOf(const RecordNumbers numbers, in LogReading reading)
{
    return numbers.cut(0, reading.snapshot);
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.spans : Span;
    import utils.interval_set : Interval;

    private ComputedRecords set(size_t snapshot, immutable(uint)[] numbers...)
    {
        return ComputedRecords(LogReading(LogRef(DocumentId(1), 1), snapshot), RecordNumbers.of(numbers.dup));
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
    assert(unite(a, b).numbers.array == [1, 2, 3, 4, 50] && unite(a, b).reading.snapshot == 100);
    assert(intersect(a, b).numbers.array == [2, 3]);
    assert(subtract(a, b).numbers.array == [1, 50]);
    assert(complement(b, a).numbers.array == [1, 50]);

    const early = set(10, 2, 5), base = set(100, 1, 2, 5, 9, 20, 60);
    const rest = complement(early, base);
    assert(rest.reading.snapshot == 10, "the shorter snapshot");
    assert(rest.numbers.array == [1, 9], "nothing past it: it wasn't judged");
    assert(unite(early, base).numbers.array == [1, 2, 5, 9]);
}

@("unite: sets of different logs are a wrong argument, of different generations a log closed")
unittest
{
    const a = set(10, 1);
    const other = ComputedRecords(LogReading(LogRef(DocumentId(2), 1), 10), RecordNumbers.of([1]));
    const anew = ComputedRecords(LogReading(LogRef(DocumentId(1), 2), 10), RecordNumbers.of([1]));
    assert(errorOf(unite(a, other)) == CoreErrorKind.badArgument);
    assert(errorOf(intersect(a, anew)) == CoreErrorKind.logClosed);
}

@("within: the records of a set within the spans of its log, nested spans joined")
unittest
{
    const a = set(100, 1, 5, 6, 12, 20, 31, 70);
    const reading = LogReading(LogRef(DocumentId(1), 1), 40);
    const spans = SpanSet.of([Span(DocumentId(1), Interval(5, 12)), Span(DocumentId(1), Interval(6, 7)),
        Span(DocumentId(1), Interval(30, 35)), Span(DocumentId(2), Interval(0, 100))],
        [reading, LogReading(LogRef(DocumentId(2), 1), 200)]);
    const inside = within(a, spans);
    assert(inside.numbers.array == [5, 6, 12, 31]);
    assert(inside.reading.snapshot == 40, "the shorter snapshot");
    const elsewhere = SpanSet.of([Span(DocumentId(2), Interval(0, 100))], [LogReading(LogRef(DocumentId(2), 1), 200)]);
    assert(within(a, elsewhere).numbers.empty, "no spans of its log");
    const anew = SpanSet.of([Span(DocumentId(1), Interval(0, 9))], [LogReading(LogRef(DocumentId(1), 2), 40)]);
    assert(errorOf(within(a, anew)) == CoreErrorKind.logClosed);
}

@("ComputedRecords.caveats: joined by the operations of sets and within, kept by cuts and slices")
unittest
{
    import log_algebra.caveats : Caveats;

    auto a = set(100, 1, 2, 3, 50), b = set(100, 2, 3, 4);
    a.caveats = Caveats([DocumentId(2)]);
    b.caveats = Caveats([DocumentId(3)], true);
    const both = Caveats([DocumentId(2), DocumentId(3)], true);
    assert(unite(a, b).caveats == both && intersect(a, b).caveats == both && subtract(a, b).caveats == both);
    assert(complement(b, a).caveats == both);
    foreach (cut; [below(a, 10), after(a, 1), before(a, 9), slice(a, 1, 2), numbers(a, 0, 5)])
        assert(cut.caveats == a.caveats);
    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    const spans = SpanSet.of([Span(DocumentId(1), Interval(0, 9))], [reading], Caveats([DocumentId(5)]));
    assert(within(a, spans).caveats == Caveats([DocumentId(2), DocumentId(5)]));
}

@("within: spans found by another clock of their log still hold: their times are their log's own")
unittest
{
    import log_algebra.clock : LogClock;
    import log_core.log_message : TimeKind;

    const a = set(100, 1, 5, 6);
    LogReading byOther = LogReading(LogRef(DocumentId(1), 1), 100, LogClock(TimeKind.Local, 5, true));
    const spans = SpanSet.of([Span(DocumentId(1), Interval(5, 6))], [byOther]);
    const inside = within(a, spans);
    assert(inside.numbers.array == [5, 6] && inside.reading.clock == a.reading.clock);
}

@("below, after, before: the records of a set cut, written out or as runs alike")
unittest
{
    const written = set(100, 2, 3, 4, 10, 11, 12);
    const runs = ComputedRecords(written.reading, RecordNumbers.ofRuns([Run(2, 4), Run(10, 12)]));
    foreach (a; [written, runs])
    {
        assert(below(a, 11).numbers.array == [2, 3, 4, 10] && below(a, 11).reading.snapshot == 11);
        assert(below(a, 500).reading.snapshot == 100, "not longer than its own");
        assert(after(a, 3).numbers.array == [4, 10, 11, 12] && after(a, 4).numbers.array == [10, 11, 12]);
        assert(before(a, 10).numbers.array == [2, 3, 4] && before(a, 2).numbers.empty && after(a, 12).numbers.empty);
        assert(slice(a, 2, 2).numbers.array == [4, 10] && slice(a, 5, 9).numbers.array == [12]);
        assert(numbers(a, 3, 10).numbers.array == [3, 4, 10]);
        assert(numbers(a, 11, uint.max).numbers.array == [11, 12], "to the last number");
    }
}

@("complement, within: over every record as one run, nothing written out but the result")
unittest
{
    const everything = ComputedRecords(set(100).reading, RecordNumbers.ofRuns([Run(0, 99)]));
    const rest = complement(set(100, 5, 50), everything);
    assert(rest.numbers.byRuns && rest.numbers.length == 98);
    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    const spans = SpanSet.of([Span(DocumentId(1), Interval(10, 19)), Span(DocumentId(1), Interval(40, 44))], [reading]);
    const inside = within(everything, spans);
    assert(inside.numbers.byRuns && inside.numbers.array == RecordNumbers.ofRuns([Run(10, 19), Run(40, 44)]).array);
}

@("slice, numbers, at, rank: by position and by record number, at the edges")
unittest
{
    const a = set(100, 3, 5, 8, 13, 21);
    assert(slice(a, 1, 2).numbers.array == [5, 8]);
    assert(slice(a, 4, 10).numbers.array == [21], "fewer at the end");
    assert(slice(a, 5, 1).numbers.empty && slice(a, 9, 1).numbers.empty);
    assert(slice(a, 1, 2).reading == a.reading);
    assert(numbers(a, 5, 13).numbers.array == [5, 8, 13]);
    assert(numbers(a, 6, 7).numbers.empty && numbers(a, 22, 30).numbers.empty);
    assert(at(a, 0) == 3 && at(a, 4) == 21);
    assert(errorOf(at(a, 5)) == CoreErrorKind.badArgument);
    size_t position;
    assert(rank(a, 13, position) && position == 3);
    assert(!rank(a, 14, position), "a record not in it is no error");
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
    assert(everyRecord.numbers.length == 50 && everyRecord.numbers.byRuns);
    assert(everyRecord.reading == LogReading(LogRef(DocumentId(1), 1), 50));
    assert(where(logs, everyRecord, sevens).numbers.array == [0, 7, 14, 21, 28, 35, 42, 49]);
    assert(first(logs, everyRecord, sevens, 2).numbers.array == [0, 7]);
    assert(last(logs, everyRecord, sevens, 2).numbers.array == [42, 49]);
    assert(first(logs, after(everyRecord, 10), sevens, 1).numbers.array == [14], "after a record: a cut of the base");
    assert(last(logs, before(everyRecord, 40), sevens, 1).numbers.array == [35]);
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
    const spans = SpanSet.of([Span(DocumentId(1), Interval(100, 129)), Span(DocumentId(1), Interval(3000, 3009))],
        [everyRecord.reading]);
    const sevens = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const found = where(t.evaluation, within(everyRecord, spans), sevens);
    assert(found.numbers.array == [105, 112, 119, 126, 3003], "the records of the spans only");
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
    assert(all(later.evaluation, DocumentId(1)).reading.log.generation == 2);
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
