//! The operations of the record sets over spans, run at once: the blocks of a log between its
//! openings and closings (blocks), its runs of records by gaps of time (gapRuns), spans picked
//! by their status or depth (unclosed, orphans, overLimit, atDepth), the records at their
//! bounds (starts, ends), their lengths (durations), and the relations in time between spans
//! of any logs (overlapping, containing, during). Each scans a log once into a small table of
//! marked records (LogSource.mark), then pure functions build the spans (log_algebra/blocks,
//! log_algebra/gap_runs, log_algebra/span_relations). The times of spans are in the own time
//! of their logs: put on the common axis by the clocks of the evaluation when compared.
module log_algebra.span_operations;

import domain.document_id : DocumentId;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.key : Key, KeyKind;
import log_algebra.log_source : LogSources, MarkedRecord;
import log_algebra.predicate : Predicate;
import domain.time_search : TimeInterval;
import log_algebra.spans : Span, SpanSet, SpanStatus;
import log_algebra.table : Table;
import log_algebra.value : Elapsed;

//! No limit to the length of a block
enum Elapsed noMaxSpan = Elapsed(long.max);

//! @returns the blocks of the log of `base` between the records `open` matches and those
//!   `close` matches, paired by `key`, by a stack (nested ones deeper: Span.depth): closed,
//!   over the limit (closed, longer than `maxSpan`), unclosed (to the last record of the base),
//!   a closing alone (orphanClose). Marked undecided if a block is unclosed and the log may
//!   grow past the base (log_ref.mayGrow). A log without a time column has blocks without time
//! @throws CoreException: badArgument for a predicate or key the log can't take, a negative
//!   `maxSpan` or one on a log without time; logClosed; cancelled
SpanSet blocks(LogSources logs, const ComputedRecords base, const Predicate open, const Predicate close,
    const Key key = Key.none, Elapsed maxSpan = noMaxSpan)
{
    import log_algebra.blocks : BlockRules, pairBlocks;
    import log_algebra.caveats : Caveats;
    import log_algebra.core_error : badArgument;
    import K = log_algebra.key;
    import P = log_algebra.predicate;
    import log_algebra.log_ref : mayGrow;
    import log_algebra.spans : noTime;
    import log_core.column_lookup : firstTimeColumn;

    enum op = "blocks";
    if (maxSpan.ns < 0)
        throw badArgument(op, "a negative maxSpan", "give a duration of 0 or more");
    auto source = logs.of(base.reading.log.log, op);
    const columns = source.columns;
    if (maxSpan != noMaxSpan && firstTimeColumn(columns) < 0)
        throw badArgument(op, "maxSpan on a log without a time column", "leave maxSpan out");
    // Two scans, one per filter: in one scan the regular expressions of the two would take
    // turns on every record, and std.regex makes its engine anew at each turn under the lock
    // of the GC (12.6 s against 0.5 s on a DLT log of 1 GB: docs/experiments/
    // 2026-11-23-blocks-two-regexes.md). One scan again, without mergedMarks, once the engine
    // of regular expressions is our own: docs/backlog.md, the item of our own copy of
    // std.regex. The progress of the evaluation counts the records of the base twice
    const compiledKey = K.compile(key, columns, op);
    const opening = source.mark(base, [P.compile(open, columns, op)], compiledKey, op);
    const closing = source.mark(base, [P.compile(close, columns, op)], compiledKey, op);
    const reading = opening.reading.snapshot <= closing.reading.snapshot ? opening.reading : closing.reading;
    const numbers = base.numbers.cut(0, reading.snapshot);
    if (numbers.empty)
        return SpanSet.of(null, [reading], base.caveats);
    const lastRecord = numbers.at(numbers.length - 1);
    // The closings as bit 2: a filter of its own was bit 1 in its scan
    auto closings = closing.rows.dup;
    foreach (ref row; closings)
        row.matched = 2;
    auto spans = pairBlocks(reading.log.log, mergedMarks(opening.rows, closings),
        BlockRules(1, 2, key.kind != KeyKind.none, maxSpan.ns),
        lastRecord);
    bool unclosed;
    foreach (ref span; spans)
        unclosed |= span.status == SpanStatus.unclosed;
    Caveats caveats = base.caveats;
    if (unclosed)
    {
        // Their end is the last record of the base: the last time up to it, read once
        long end;
        const hasEnd = firstTimeColumn(columns) >= 0 && source.lastTime(end, lastRecord + 1, op);
        foreach (ref span; spans)
            if (span.status == SpanStatus.unclosed && hasEnd)
            {
                span.end = end;
                if (span.start != noTime && span.end < span.start) // a clock gone back
                {
                    span.end = span.start;
                    span.start = end;
                }
            }
        // The next records of a growing log may close them
        caveats = caveats.join(Caveats(null, mayGrow(reading, source.reading)));
    }
    return SpanSet.of(spans, [reading], caveats);
}

//! @returns the rows of `a` and `b` (each in the order of their numbers) in that order, a
//!   record of both once, the bits of both
MarkedRecord[] mergedMarks(const(MarkedRecord)[] a, const(MarkedRecord)[] b) pure nothrow
{
    auto merged = new MarkedRecord[](0);
    merged.reserve(a.length + b.length);
    size_t i, j;
    while (i < a.length || j < b.length)
        if (j == b.length || (i < a.length && a[i].record < b[j].record))
            merged ~= a[i++];
        else if (i == a.length || b[j].record < a[i].record)
            merged ~= b[j++];
        else
        {
            MarkedRecord both = a[i++];
            both.matched |= b[j++].matched;
            merged ~= both;
        }
    return merged;
}

//! @returns the runs of the records of `a` (by `key`, or all together) where none comes more
//!   than `gap` after the one before it; a time going back makes no gap, a run spans the least
//!   and the most of its times. Records without a time are passed. Marked undecided if the log
//!   may grow past `a` (its last runs may go on: log_ref.mayGrow)
//! @throws CoreException: badArgument for a negative `gap`, a key the log can't take or a log
//!   without a time column; logClosed; cancelled
SpanSet gapRuns(LogSources logs, const ComputedRecords a, Elapsed gap, const Key key = Key.none)
{
    import log_algebra.caveats : Caveats;
    import log_algebra.core_error : badArgument;
    import log_algebra.gap_runs : GapPoint, gapRunsOf;
    import log_algebra.key : compile;
    import log_algebra.log_ref : mayGrow, sharedReading;

    enum op = "gapRuns";
    if (gap.ns < 0)
        throw badArgument(op, "a negative gap", "give a duration of 0 or more");
    auto source = logs.of(a.reading.log.log, op);
    const reading = sharedReading(a.reading, source.reading, op);
    GapPoint[] points;
    if (key.kind == KeyKind.none)
    {
        // Time alone: no record decoded
        const times = source.timesOf(a, op);
        points.reserve(times.length);
        foreach (timed; times)
            points ~= GapPoint(timed.record, timed.ns);
    }
    else
        points = source.keyedTimesOf(a, compile(key, source.columns, op), op);
    // Its last runs may go on with the next records of a growing log
    const caveats = a.caveats.join(Caveats(null, points.length && mayGrow(reading, source.reading)));
    return SpanSet.of(gapRunsOf(reading.log.log, points, gap.ns, key.kind != KeyKind.none), [reading], caveats);
}

//! @returns the spans of `s` a block left unclosed
SpanSet unclosed(const SpanSet s)
{
    return picked(s, (ref const Span span) => span.status == SpanStatus.unclosed);
}

//! @returns the spans of `s` of a closing without an opening
SpanSet orphans(const SpanSet s)
{
    return picked(s, (ref const Span span) => span.status == SpanStatus.orphanClose);
}

//! @returns the spans of `s` over the limit of their length
SpanSet overLimit(const SpanSet s)
{
    return picked(s, (ref const Span span) => span.status == SpanStatus.overLimit);
}

//! @returns the spans of `s` nested from `min` to `max` deep (Span.depth: 0, 0 the outer ones)
SpanSet atDepth(const SpanSet s, uint min, uint max)
{
    return picked(s, (ref const Span span) => span.depth >= min && span.depth <= max);
}

// The spans of `s` `keep` keeps, with its readings and caveats: in memory, no log read
private SpanSet picked(const SpanSet s, scope bool delegate(ref const Span) keep)
{
    Span[] kept;
    foreach (ref span; s.spans)
        if (keep(span))
            kept ~= span;
    return SpanSet.of(kept, s.readings, s.caveats);
}

//! @returns the first record of each span of `s` of the log `log`, as the evaluation reads it
//! @throws CoreException: logClosed, cancelled (LogSources.of)
ComputedRecords starts(LogSources logs, const SpanSet s, DocumentId log)
{
    return bounds("starts", logs, s, log, true);
}

//! @returns the last record of each span of `s` of the log `log`; ditto
ComputedRecords ends(LogSources logs, const SpanSet s, DocumentId log)
{
    return bounds("ends", logs, s, log, false);
}

private ComputedRecords bounds(string op, LogSources logs, const SpanSet s, DocumentId log, bool first)
{
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;

    LogReading reading;
    if (!s.readingOf(log, reading))
        return ComputedRecords(logs.of(log, op).reading, RecordNumbers.init, s.caveats);
    reading.clock = logs.of(log, op).reading.clock; // the spans hold no time of the axis: no clock to keep
    uint[] numbers;
    foreach (ref span; s.ofLog(log).spans)
    {
        const record = first ? span.records.first : span.records.last;
        if (record < reading.snapshot)
            numbers ~= cast(uint) record;
    }
    return ComputedRecords(reading, RecordNumbers.of(numbers), s.caveats);
}

//! @returns a row a span of `s`, in its order: log, first and last records, start (on the
//!   common axis, by the clock of the evaluation), duration, status, depth; no start and
//!   duration for a span without time
//! @throws CoreException: logClosed, cancelled (LogSources.of)
Table durations(LogSources logs, const SpanSet s)
{
    import log_algebra.clock : minus;
    import log_algebra.spans : noTime;
    import log_algebra.table : Cell, CellType, Field, NoValue, TableBuilder;
    import std.conv : to;

    static immutable fields = [Field("log", CellType.integer), Field("first", CellType.integer),
        Field("last", CellType.integer), Field("start", CellType.time), Field("duration", CellType.duration),
        Field("status", CellType.text), Field("depth", CellType.integer)];
    auto builder = TableBuilder(fields);
    foreach (ref span; s.spans)
    {
        const clock = logs.of(span.log, "durations").reading.clock;
        const timed = span.start != noTime && span.end != noTime;
        builder.addRow([Cell(long(span.log.toInt)), Cell(cast(long) span.records.first),
            Cell(cast(long) span.records.last), span.start != noTime ? Cell(clock.onAxis(span.start)) : Cell(NoValue()),
            timed ? Cell(minus(span.end, span.start)) : Cell(NoValue()), Cell(span.status.to!string),
            Cell(long(span.depth))]);
    }
    return builder.build();
}

//! @returns the spans of `s` that share a time with a span of `t` (any logs, on the common
//!   axis by the clocks of the evaluation; bounds included); spans without time are in none.
//!   Marked for every pair of a log of the result and a log of `t` of clocks not aligned
//! @throws CoreException: logClosed, cancelled (LogSources.of)
SpanSet overlapping(LogSources logs, const SpanSet s, const SpanSet t)
{
    import R = log_algebra.span_relations;

    return related("overlapping", logs, s, t, &R.overlapping);
}

//! @returns the spans of `s` within which a span of `t` lies; ditto
SpanSet containing(LogSources logs, const SpanSet s, const SpanSet t)
{
    import R = log_algebra.span_relations;

    return related("containing", logs, s, t, &R.containing);
}

//! @returns the spans of `s` that lie within a span of `t`; ditto
SpanSet during(LogSources logs, const SpanSet s, const SpanSet t)
{
    import R = log_algebra.span_relations;

    return related("during", logs, s, t, &R.during);
}

private SpanSet related(string op, LogSources logs, const SpanSet s, const SpanSet t,
    ptrdiff_t[] function(const(TimeInterval)[], const(TimeInterval)[]) pure nothrow relation)
{
    import log_algebra.caveats : Caveats;
    import log_algebra.log_ref : LogReading;
    import log_algebra.spans : noTime;

    LogReading[DocumentId] now; // the reading of each log by the evaluation: its clock
    LogReading readingOf(DocumentId log)
    {
        if (auto known = log in now)
            return *known;
        return now[log] = logs.of(log, op).reading;
    }

    // The spans with a time, on the common axis, and where they are in their set
    void onAxis(const SpanSet set, out TimeInterval[] intervals, out size_t[] at)
    {
        foreach (i, ref span; set.spans)
            if (span.start != noTime && span.end != noTime)
            {
                const clock = readingOf(span.log).clock;
                intervals ~= TimeInterval(clock.onAxis(span.start), clock.onAxis(span.end));
                at ~= i;
            }
    }

    TimeInterval[] sTimes, tTimes;
    size_t[] sAt, tAt;
    onAxis(s, sTimes, sAt);
    onAxis(t, tTimes, tAt);
    const witness = relation(sTimes, tTimes);
    Span[] kept;
    bool[DocumentId] keptLogs;
    foreach (i, w; witness)
        if (w >= 0)
        {
            kept ~= s.spans[sAt[i]];
            keptLogs[s.spans[sAt[i]].log] = true;
        }
    // Every pair of a log of the result and a log of t of clocks not aligned: the relation may
    // rest on any span of t, whichever was the witness
    Caveats caveats = s.caveats.join(t.caveats);
    foreach (log, _; keptLogs)
        foreach (ref other; t.readings)
            caveats = caveats.join(Caveats.relating(readingOf(log), readingOf(other.log.log)));
    return SpanSet.of(kept, s.readings, caveats);
}

version (unittest)
{
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : canStore, noTime, storeOf, TestSource;
    import log_algebra.clock : LogClock;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.operations : all;
    import log_core.condition_values : ModelValue;
    import log_core.log_message : TimeKind;
    import log_core.rule_filter : Check;
    import utils.interval_set : Interval;

    private enum long second = 1_000_000_000;
    private immutable one = DocumentId(1), two = DocumentId(2);

    // A store of candump frames: "<seconds> <channel> <data>" each
    private RecordStore frames(string[] lines, TestSource source = null)
    {
        import formats.can.candump : CandumpFormat;
        import std.array : split;
        import std.format : format;

        string text;
        foreach (line; lines)
        {
            const parts = line.split(" ");
            text ~= format!"(%s.000000) %s 123#%s\n"(parts[0], parts[1], parts[2]);
        }
        if (source is null)
            source = new TestSource;
        source.write(text);
        return storeOf(source, new CandumpFormat());
    }

    private Predicate data(string hex)
    {
        return Predicate.condition("payload", Check.Contains, ModelValue(hex));
    }

    private CoreException errorOf(T)(lazy T action)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        return e;
    }

    private Interval[] recordsOf(const SpanSet set)
    {
        Interval[] all;
        foreach (ref span; set.spans)
            all ~= span.records;
        return all;
    }
}

@("blocks: nested by a stack, a closing alone, the time of their records in the log's own time")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB", "5 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(recordsOf(s) == [Interval(0, 3), Interval(1, 2), Interval(4, 4)]);
    assert(s.spans[0].depth == 0 && s.spans[1].depth == 1 && s.spans[2].status == SpanStatus.orphanClose);
    assert(s.spans[0].start == 1 * second && s.spans[0].end == 4 * second);
    assert(s.caveats.empty);
}

@("blocks: an opening never closed lasts to the last record of the base, its end the time of that record")
unittest
{
    import log_algebra.operations : numbers;

    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 CC", "3 can0 CC", "4 can0 CC"])]);
    const s = blocks(t.evaluation, numbers(all(t.evaluation, one), 0, 2), data("AA"), data("BB"));
    assert(recordsOf(s) == [Interval(0, 2)] && s.spans[0].status == SpanStatus.unclosed);
    assert(s.spans[0].end == 3 * second && !s.caveats.undecided, "a log not growing: decided");
}

@("blocks: on a growing log, a block still open to its end is undecided")
unittest
{
    auto source = new TestSource;
    auto store = frames(["1 can0 AA", "2 can0 CC"], source);
    source.complete(false);
    auto t = TestEvaluation([one: store]);
    assert(blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB")).caveats.undecided);
}

@("blocks: by a key, a closing closes the last opening of its key")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can1 AA", "3 can0 BB", "4 can1 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"), Key.byColumns(["channel"]));
    assert(recordsOf(s) == [Interval(0, 2), Interval(1, 3)] && s.spans[0].keyed && s.spans[0].key != s.spans[1].key);
}

@("blocks: longer than maxSpan, over the limit; maxSpan on a log without time, or negative, a wrong argument")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "9 can0 BB", "10 can0 AA", "11 can0 BB"]), two: storeOf(5)]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"), Key.none, Elapsed(5 * second));
    assert(s.spans[0].status == SpanStatus.overLimit && s.spans[1].status == SpanStatus.closed);
    const plain = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const timeless = blocks(t.evaluation, all(t.evaluation, two), plain, plain);
    assert(timeless.length > 0, "blocks need no time");
    assert(errorOf(blocks(t.evaluation, all(t.evaluation, two), plain, plain, Key.none, Elapsed(1))).error.kind
        == CoreErrorKind.badArgument);
    assert(errorOf(blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"), Key.none, Elapsed(-1)))
        .error.where == "blocks");
}

@("gapRuns: runs of records by gaps, by a key or all together; a log without time a wrong argument")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can1 AA", "3 can0 AA", "20 can0 AA", "21 can1 AA"]),
        two: storeOf(3)]);
    const together = gapRuns(t.evaluation, all(t.evaluation, one), Elapsed(5 * second));
    assert(recordsOf(together) == [Interval(0, 2), Interval(3, 4)]);
    const byChannel = gapRuns(t.evaluation, all(t.evaluation, one), Elapsed(5 * second), Key.byColumns(["channel"]));
    assert(recordsOf(byChannel) == [Interval(0, 2), Interval(1, 1), Interval(3, 3), Interval(4, 4)]);
    assert(errorOf(gapRuns(t.evaluation, all(t.evaluation, two), Elapsed(1))).error.kind == CoreErrorKind.badArgument);
    assert(errorOf(gapRuns(t.evaluation, all(t.evaluation, one), Elapsed(-1))).error.kind == CoreErrorKind.badArgument);
}

version (unittest)
{
    // Blocks of every status: [0,3] [1,2] nested, [4] alone, [5,6] over 10 s, [7] unclosed
    private SpanSet everyStatus(ref TestEvaluation t)
    {
        return blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"), Key.none, Elapsed(10 * second));
    }

    private string[] everyStatusFrames()
    {
        return ["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB", "5 can0 BB", "6 can0 AA", "20 can0 BB",
            "30 can0 AA"];
    }
}

@("unclosed: the spans of blocks left unclosed, the readings and caveats of the set kept")
unittest
{
    auto t = TestEvaluation([one: frames(everyStatusFrames)]);
    const s = everyStatus(t);
    assert(recordsOf(unclosed(s)) == [Interval(7, 7)] && unclosed(s).readings == s.readings);
}

@("orphans: the spans of closings without an opening")
unittest
{
    auto t = TestEvaluation([one: frames(everyStatusFrames)]);
    assert(recordsOf(orphans(everyStatus(t))) == [Interval(4, 4)]);
}

@("overLimit: the spans of blocks longer than their limit")
unittest
{
    auto t = TestEvaluation([one: frames(everyStatusFrames)]);
    assert(recordsOf(overLimit(everyStatus(t))) == [Interval(5, 6)]);
}

@("atDepth: the spans nested from min to max deep")
unittest
{
    auto t = TestEvaluation([one: frames(everyStatusFrames)]);
    const s = everyStatus(t);
    assert(recordsOf(atDepth(s, 1, uint.max)) == [Interval(1, 2)]);
    assert(atDepth(s, 0, 0).length == s.length - 1);
}

@("starts: the first records of the spans of a log, read by the clock of the evaluation")
unittest
{
    import log_algebra.operations : intersect;

    auto store = frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB"]);
    auto t = TestEvaluation([one: store, two: storeOf(3)]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(starts(t.evaluation, s, one).numbers.array == [0, 1]);
    assert(starts(t.evaluation, s, two).numbers.empty, "no spans of that log");
    auto later = TestEvaluation([one: store]);
    later.logs.clocks[one] = LogClock(TimeKind.None, 7 * second, true);
    const firsts = starts(later.evaluation, s, one);
    assert(intersect(firsts, all(later.evaluation, one)).numbers.array == [0, 1], "spans hold under another clock");
}

@("ends: the last records of the spans of a log")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(ends(t.evaluation, s, one).numbers.array == [2, 3]);
}

@("durations: a row a span: its log, records, start on the common axis, length, status, depth")
unittest
{
    import log_algebra.table : Cell;
    import std.sumtype : match;

    auto t = TestEvaluation([one: frames(["1 can0 AA", "4 can0 BB", "6 can0 BB"])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    const table = durations(t.evaluation, blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB")));
    long number(size_t row, string field) => table.cell(row, table.fieldIndex(field)).match!((long v) => v, _ => -1);
    string text(size_t row, string field) => table.cell(row, table.fieldIndex(field)).match!((string v) => v, _ => null);
    assert(table.rowCount == 2);
    assert(number(0, "log") == 1 && number(0, "first") == 0 && number(0, "last") == 1);
    assert(number(0, "start") == 101 * second && number(0, "duration") == 3 * second);
    assert(text(0, "status") == "closed" && number(0, "depth") == 0);
    assert(text(1, "status") == "orphanClose" && number(1, "duration") == 0);
}

version (unittest)
{
    // Blocks [10,20] [30,35] of log one, [12,15] [33,50] of log two
    private void twoLogs(ref TestEvaluation t, out SpanSet s, out SpanSet u)
    {
        s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
        u = blocks(t.evaluation, all(t.evaluation, two), data("AA"), data("BB"));
    }

    private RecordStore[DocumentId] twoLogStores()
    {
        return [one: frames(["10 can0 AA", "20 can0 BB", "30 can0 AA", "35 can0 BB"]),
            two: frames(["12 can0 AA", "15 can0 BB", "33 can0 AA", "50 can0 BB"])];
    }
}

@("overlapping: spans of s that share a time with a span of t of another log, on the common axis")
unittest
{
    auto t = TestEvaluation(twoLogStores);
    SpanSet s, u;
    twoLogs(t, s, u);
    assert(recordsOf(overlapping(t.evaluation, s, u)) == [Interval(0, 1), Interval(2, 3)]);
    assert(overlapping(t.evaluation, s, u).caveats.empty, "both UTC");
}

@("containing: spans of s a span of t lies within")
unittest
{
    auto t = TestEvaluation(twoLogStores);
    SpanSet s, u;
    twoLogs(t, s, u);
    assert(recordsOf(containing(t.evaluation, s, u)) == [Interval(0, 1)]);
}

@("during: spans of s that lie within a span of t")
unittest
{
    auto t = TestEvaluation(twoLogStores);
    SpanSet s, u;
    twoLogs(t, s, u);
    assert(recordsOf(during(t.evaluation, u, s)) == [Interval(0, 1)]);
}

@("overlapping: by the clocks of the evaluation; logs of clocks not aligned marked")
unittest
{
    auto t = TestEvaluation([one: frames(["10 can0 AA", "20 can0 BB"]), two: frames(["3612 can0 AA", "3615 can0 BB"])]);
    t.logs.clocks[two] = LogClock(TimeKind.Local, -3600 * second);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    const u = blocks(t.evaluation, all(t.evaluation, two), data("AA"), data("BB"));
    const found = overlapping(t.evaluation, s, u);
    assert(recordsOf(found) == [Interval(0, 1)] && found.caveats.unaligned == [one, two]);
}

@("blocks: on a growing log, a block still open is undecided, whatever the base")
unittest
{
    import log_algebra.operations : numbers;

    auto source = new TestSource;
    auto store = frames(["1 can0 AA", "2 can0 CC", "3 can0 CC"], source);
    source.complete(false);
    auto t = TestEvaluation([one: store]);
    const s = blocks(t.evaluation, numbers(all(t.evaluation, one), 0, 1), data("AA"), data("BB"));
    assert(s.caveats.undecided, "the next records may close it");
}

@("blocks: the end of an unclosed block whose last record has no time: the last time before it")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto t = TestEvaluation([one: storeOf(new TestSource("(1.000000) can0 123#AA\n(2.000000) can0 123#CC\nno time\n"),
        new CandumpFormat())]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(s.spans[0].records == Interval(0, 2) && s.spans[0].end == 2 * second);
}

@("blocks: a closing earlier in time than its opening: the least and the most of their times; durations not negative")
unittest
{
    import log_algebra.table : Cell;
    import std.sumtype : match;

    auto t = TestEvaluation([one: frames(["50 can0 AA", "30 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(s.spans[0].start == 30 * second && s.spans[0].end == 50 * second);
    const table = durations(t.evaluation, s);
    assert(table.cell(0, table.fieldIndex("duration")).match!((long v) => v, _ => -1) == 20 * second);
}

@("gapRuns: on a growing log, its runs may go on: undecided, whatever the set")
unittest
{
    import log_algebra.operations : numbers;

    auto source = new TestSource;
    auto store = frames(["1 can0 AA", "2 can0 AA", "3 can0 CC"], source);
    source.complete(false);
    auto t = TestEvaluation([one: store]);
    assert(gapRuns(t.evaluation, numbers(all(t.evaluation, one), 0, 1), Elapsed(5 * second)).caveats.undecided);
    auto loaded = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AA"])]);
    assert(!gapRuns(loaded.evaluation, all(loaded.evaluation, one), Elapsed(5 * second)).caveats.undecided);
}

@("overlapping: every pair of logs of the result and of t of clocks not aligned marked, whichever span related")
unittest
{
    auto t = TestEvaluation([one: frames(["10 can0 AA", "20 can0 BB"]), two: frames(["12 can0 AA", "15 can0 BB"]),
        DocumentId(3): frames(["100 can0 AA", "200 can0 BB"])]);
    t.logs.clocks[DocumentId(3)] = LogClock(TimeKind.Local);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    import log_algebra.spans : Span;

    const u2 = blocks(t.evaluation, all(t.evaluation, two), data("AA"), data("BB"));
    const u3 = blocks(t.evaluation, all(t.evaluation, DocumentId(3)), data("AA"), data("BB"));
    Span[] both = u2.spans.dup ~ u3.spans.dup;
    const u = SpanSet.of(both, u2.readings ~ u3.readings);
    const found = overlapping(t.evaluation, s, u);
    assert(recordsOf(found) == [Interval(0, 1)] && found.caveats.unaligned == [one, DocumentId(3)]);
}

@("blocks: a record both an opening and a closing, found by the two scans, closes a block or opens one")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AABB", "3 can0 AABB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(recordsOf(s) == [Interval(0, 1), Interval(2, 2)]);
    assert(s.spans[0].status == SpanStatus.closed && s.spans[1].status == SpanStatus.unclosed);
}

@("mergedMarks: the rows of two marks in the order of their numbers, a record of both once with both bits")
unittest
{
    import log_algebra.log_source : MarkedRecord;

    MarkedRecord row(uint record, uint matched)
    {
        MarkedRecord r;
        r.record = record;
        r.matched = matched;
        return r;
    }

    const merged = mergedMarks([row(1, 1), row(4, 1), row(6, 1)], [row(2, 2), row(4, 2), row(7, 2)]);
    uint[] records, bits;
    foreach (ref r; merged)
    {
        records ~= r.record;
        bits ~= r.matched;
    }
    assert(records == [1, 2, 4, 6, 7] && bits == [1, 2, 3, 1, 2]);
}

@("durations: a span across the whole axis has the longest duration, not a negative one")
unittest
{
    import log_algebra.spans : Span;
    import log_algebra.table : Cell;
    import std.sumtype : match;

    auto t = TestEvaluation([one: frames(["1 can0 AA"])]);
    Span span;
    span.log = one;
    span.records = Interval(0, 0);
    span.start = long.min + 1;
    span.end = long.max;
    const table = durations(t.evaluation, SpanSet.of([span], [all(t.evaluation, one).reading]));
    assert(table.cell(0, table.fieldIndex("duration")).match!((long v) => v, _ => -1) == long.max);
}

