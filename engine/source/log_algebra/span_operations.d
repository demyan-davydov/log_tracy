//! The operations of the record sets over spans, run at once: the blocks of a log between its
//! openings and closings (blocks), its runs of records by gaps of time (gapRuns), spans picked
//! by their status or depth (unclosed, orphans, overLimit, atDepth), the records at their
//! bounds (starts, ends), their lengths (durations), a part of them (slice), their windows of
//! time (spanWindows), and the relations in time between spans of any logs (overlapping,
//! containing, during). Each scans a log once into a small table of
//! marked records (LogSource.mark), then pure functions build the spans (log_algebra/blocks,
//! log_algebra/gap_runs, log_algebra/span_relations). The times of spans are in the own time
//! of their logs: put on the common axis by the clocks of the evaluation when compared.
module log_algebra.span_operations;

import domain.document_id : DocumentId;
import domain.time_search : TimeInterval;
import log_algebra.caveats : Caveated, Caveats, caveatsBy;
import log_algebra.clock : LogClock;
import log_algebra.computed_records : ComputedRecords, heldBy;
import log_algebra.key : Key, KeyKind;
import log_algebra.log_source : Direction, LogSources;
import log_algebra.predicate : Predicate;
import log_algebra.spans : Span, SpanSet, SpanStatus;
import log_algebra.table : Table;
import log_algebra.time_windows : TimeWindows;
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
Caveated!SpanSet blocks(LogSources logs, const Caveated!ComputedRecords base, const Predicate open,
    const Predicate close, const Key key = Key.none, Elapsed maxSpan = noMaxSpan)
{
    import log_algebra.blocks : BlockRules, pairBlocks;
    import log_algebra.core_error : badArgument;
    import K = log_algebra.key;
    import P = log_algebra.predicate;
    import log_algebra.log_ref : mayGrow;
    import log_algebra.spans : noTime;
    import log_algebra.utils.key_table : KeyTable;
    import log_core.column_lookup : firstTimeColumn;

    enum op = "blocks";
    if (maxSpan.ns < 0)
        throw badArgument(op, "a negative maxSpan", "give a duration of 0 or more");
    const set = base.value;
    auto source = logs.of(set.reading.log.log, op);
    const columns = source.columns;
    if (maxSpan != noMaxSpan && firstTimeColumn(columns) < 0)
        throw badArgument(op, "maxSpan on a log without a time column", "leave maxSpan out");
    // One scan marks both: the openings are bit 1 of a record, the closings bit 2, a record of both
    // has both. (Two scans, one per filter, were the way round std.regex, which made its engine
    // anew at each turn of two expressions: docs/experiments/2026-11-23-blocks-two-regexes.md,
    // docs/experiments/2026-11-25-merged-marks.md)
    const compiledKey = K.compile(key, columns, source.reading.clock, op);
    KeyTable!() keys;
    const marked = source.mark(set, [P.compile(open, columns, op), P.compile(close, columns, op)], compiledKey, keys, op);
    const reading = marked.reading;
    const numbers = heldBy(set.numbers, reading);
    if (numbers.empty)
        return Caveated!SpanSet(SpanSet.of(null, [reading], key),
            caveatsBy(base, reading));
    const lastRecord = numbers.at(numbers.length - 1);
    auto spans = pairBlocks(reading.log.log, marked.rows, BlockRules(1, 2, maxSpan.ns), lastRecord);
    bool unclosed;
    foreach (ref span; spans)
        unclosed |= span.block.status == SpanStatus.unclosed;
    Caveats caveats = caveatsBy(base, reading);
    if (unclosed)
    {
        // Their end is the last record of the base: the last time up to it, read once
        long end;
        const hasEnd = firstTimeColumn(columns) >= 0
            && source.edgeTime(ComputedRecords.allBelow(reading, lastRecord + 1), Direction.backward, end, op);
        foreach (ref span; spans)
            if (span.block.status == SpanStatus.unclosed && hasEnd)
            {
                span.time.end = end;
                if (span.time.start != noTime && span.time.end < span.time.start) // a clock gone back
                {
                    span.time.end = span.time.start;
                    span.time.start = end;
                }
            }
        // The next records of a growing log may close them
        caveats = caveats.join(Caveats(null, mayGrow(reading, source.reading)));
    }
    return Caveated!SpanSet(SpanSet.of(spans, [reading], key), caveats);
}

//! @returns the runs of the records of `a` (by `key`, or all together) where none comes more
//!   than `gap` after the one before it; a time going back makes no gap, a run spans the least
//!   and the most of its times. Records without a time are passed. Marked undecided if the log
//!   may grow past `a` (its last runs may go on: log_ref.mayGrow)
//! @throws CoreException: badArgument for a negative `gap`, a key the log can't take or a log
//!   without a time column; logClosed; cancelled
Caveated!SpanSet gapRuns(LogSources logs, const Caveated!ComputedRecords a, Elapsed gap, const Key key = Key.none)
{
    import log_algebra.core_error : badArgument;
    import log_algebra.gap_runs : gapRunsOf;
    import log_algebra.key : compile;
    import log_algebra.log_ref : mayGrow, sharedReading;

    enum op = "gapRuns";
    if (gap.ns < 0)
        throw badArgument(op, "a negative gap", "give a duration of 0 or more");
    const set = a.value;
    auto source = logs.of(set.reading.log.log, op);
    const reading = sharedReading(set.reading, source.reading, op);
    Span[] runs;
    size_t points;
    if (key.kind == KeyKind.none)
    {
        const times = source.timesOf(set, op); // time alone: no record decoded
        points = times.length;
        runs = gapRunsOf(reading.log.log, times, gap.ns);
    }
    else
    {
        const keyed = source.keyedTimesOf(set, compile(key, source.columns, source.reading.clock, op), op);
        points = keyed.length;
        runs = gapRunsOf(reading.log.log, keyed, gap.ns, true);
    }
    // Its last runs may go on with the next records of a growing log
    const caveats = caveatsBy(a, reading)
        .join(Caveats(null, points && mayGrow(reading, source.reading)));
    return Caveated!SpanSet(SpanSet.of(runs, [reading], key), caveats);
}

//! @returns the spans of `s` a block left unclosed
Caveated!SpanSet unclosed(const Caveated!SpanSet s)
{
    return picked(s, (ref const Span span) => span.block.status == SpanStatus.unclosed);
}

//! @returns the spans of `s` of a closing without an opening
Caveated!SpanSet orphans(const Caveated!SpanSet s)
{
    return picked(s, (ref const Span span) => span.block.status == SpanStatus.orphanClose);
}

//! @returns the spans of `s` over the limit of their length
Caveated!SpanSet overLimit(const Caveated!SpanSet s)
{
    return picked(s, (ref const Span span) => span.block.status == SpanStatus.overLimit);
}

//! @returns the spans of `s` nested from `min` to `max` deep (Span.depth: 0, 0 the outer ones)
Caveated!SpanSet atDepth(const Caveated!SpanSet s, uint min, uint max)
{
    return picked(s, (ref const Span span) => span.block.depth >= min && span.block.depth <= max);
}

// The spans of `s` `keep` keeps, with its readings and caveats: in memory, no log read
private Caveated!SpanSet picked(const Caveated!SpanSet s, scope bool delegate(ref const Span) keep)
{
    Span[] kept;
    foreach (ref span; s.value.spans)
        if (keep(span))
            kept ~= span;
    return Caveated!SpanSet(s.value.withSpans(kept), s.caveats);
}

//! @returns `count` spans of `s` from its position `offset`, fewer at its end: in an array of their own (a slice kept
//!   holds no more), of the logs and the key of `s`. Named by its count: it was slice, and the ends of a slice are
//!   `from` and `to` (of an array of JS, of the scripts' slice), so a call of one was read as the other
Caveated!SpanSet sliceByCount(const Caveated!SpanSet s, size_t offset, size_t count)
{
    const all = s.value.spans;
    const from = offset < all.length ? offset : all.length;
    const end = count < all.length - from ? from + count : all.length;
    return Caveated!SpanSet(s.value.withSpans(all[from .. end]), s.caveats);
}

//! @returns the spans of `s` at its positions [from, to), as an array's slice: none when `to` is `from` or before
//!   it, to its end when `to` is past it (size_t.max: to its end); as sliceByCount gives them
Caveated!SpanSet slice(const Caveated!SpanSet s, size_t from, size_t to)
{
    return sliceByCount(s, from, to == size_t.max ? size_t.max : to > from ? to - from : 0);
}

//! @returns the windows of time of the spans of `s` with a time (log_algebra/time_windows), each
//!   a microsecond past the last record of its span (TimeWindows.through), on the common axis by
//!   the clocks of the evaluation and made by them (within refuses them once a clock is set anew);
//!   those that overlap joined. The caveats of `s`
//! @throws CoreException: badArgument for spans of a log without a time column; logClosed, cancelled (LogSources.of)
Caveated!TimeWindows spanWindows(LogSources logs, const Caveated!SpanSet s)
{
    import log_algebra.log_ref : LogReading;

    LogReading[] sources;
    foreach (ref reading; s.value.readings)
        sources ~= timedReading(logs, reading.log.log, "windows");
    TimeInterval[] intervals;
    foreach (ref span; s.value.spans)
        foreach (ref source; sources)
            if (source.log.log == span.log && span.time.known)
            {
                const time = axisTime(span, source.clock);
                intervals ~= TimeWindows.through(time.first, time.last); // its last record in, seen by the model
            }
    return Caveated!TimeWindows(TimeWindows.of(intervals, sources), s.caveats);
}

// The time of `span`, known, on the common axis by `clock`
private TimeInterval axisTime(ref const Span span, in LogClock clock) pure nothrow @nogc
{
    return TimeInterval(clock.onAxis(span.time.start), clock.onAxis(span.time.end));
}

//! @returns the first record of each span of `s` of the log `log`, as the evaluation reads it;
//!   marked if one is gone
//! @throws CoreException: logClosed, cancelled (LogSources.of)
Caveated!ComputedRecords starts(LogSources logs, const Caveated!SpanSet s, DocumentId log)
{
    return bounds("starts", logs, s, log, true);
}

//! @returns the last record of each span of `s` of the log `log`; ditto
Caveated!ComputedRecords ends(LogSources logs, const Caveated!SpanSet s, DocumentId log)
{
    return bounds("ends", logs, s, log, false);
}

private Caveated!ComputedRecords bounds(string op, LogSources logs, const Caveated!SpanSet s, DocumentId log,
    bool first)
{
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;

    const now = logs.of(log, op).reading;
    LogReading reading;
    if (!s.value.readingOf(log, now.clock, reading))
        return Caveated!ComputedRecords(ComputedRecords(now, RecordNumbers.init), s.caveats);
    if (now.first > reading.first)
        reading.first = now.first;
    uint[] numbers;
    foreach (ref span; s.value.ofLog(log).spans)
    {
        if (span.count == 0)
            continue; // no first or last record
        const record = first ? span.from : span.last;
        if (record < reading.snapshot)
            numbers ~= cast(uint) record;
    }
    const all = ComputedRecords(reading, RecordNumbers.of(numbers));
    return Caveated!ComputedRecords(ComputedRecords(reading, heldBy(all.numbers, reading)),
        s.caveats.join(Caveats.losing(all, reading)));
}

//! @returns a row a span of `s`, in its order: log, its records from and to ([from, to)), startTime (by the clock
//!   of the evaluation, LogClock.valueTime: on the common axis, since boot of logs whose time is since boot alone),
//!   durationMs, status, depth; no startTime and durationMs for a span without time; then the cells of the key its
//!   spans were made by. The fields are named as a program reads them: durationMs holds nanoseconds, as every
//!   duration cell does, and becomes milliseconds where a program or an answer reads it
//!   (SpanSet.key; none: no fields), as groupBy has them: read from the first record of the span
//!   (of a closing alone, by the closing expression); no value, marked, where that record is gone.
//!   The caveats of `s`
//! @throws CoreException: badArgument for a key the log can't take, or of columns of other
//!   kinds in the logs of `s`; logClosed, cancelled
Caveated!Table durations(LogSources logs, const Caveated!SpanSet s)
{
    import log_algebra.clock : minus;
    import log_algebra.spans : noTime;
    import log_algebra.table : Cell, CellType, Field, NoValue, TableBuilder;
    import std.conv : to;

    // Of logs whose time is since boot alone, a start since boot: on no axis of dates (as histogram)
    bool sinceBoot = s.value.readings.length > 0;
    foreach (ref reading; s.value.readings)
        sinceBoot = sinceBoot && logs.of(reading.log.log, "durations").reading.clock.bootTimeOnly;
    // its records [from, to) and its time by what it is (startTime, durationMs), as every range and time of a program
    // (first, length, start, duration until 2026-12-20: docs/stories/top-messages-pages.md)
    const fields = [Field("log", CellType.integer), Field("from", CellType.integer),
        Field("to", CellType.integer), Field("startTime", sinceBoot ? CellType.duration : CellType.time),
        Field("durationMs", CellType.duration), Field("status", CellType.text), Field("depth", CellType.integer)];
    const key = s.value.key;
    SpanKeys keys;
    if (key.kind != KeyKind.none)
        keys = spanKeys(logs, s.value, key);
    auto builder = TableBuilder((fields ~ keys.fields).idup);
    foreach (ref span; s.value.spans)
    {
        const clock = logs.of(span.log, "durations").reading.clock;
        const start = span.time.start;
        Cell[] row = [Cell(long(span.log.toInt)), Cell(cast(long) span.from), Cell(cast(long) span.to),
            start == noTime ? Cell(NoValue()) : Cell(clock.valueTime(start)),
            span.time.known ? Cell(minus(span.time.end, start)) : Cell(NoValue()), Cell(span.block.status.to!string),
            Cell(long(span.block.depth))];
        if (key.kind != KeyKind.none)
            row ~= keys.cellsOf(span);
        builder.addRow(row);
    }
    return Caveated!Table(builder.build(), s.caveats.join(keys.caveats));
}

// The cells of the keys of spans, read from their first records: for each first record, its
// key as an opening and as a closing record (no value where it has none), by its log
private struct SpanKeys
{
    import log_algebra.table : Cell, Field;

    immutable(Field)[] fields;
    immutable(Cell)[][uint][DocumentId] byRecord; // the cells of both roles, one after the other
    Caveats caveats; // the logs whose first records of spans are gone

    // The cells of the key of `span`, read from its first record in its role
    Cell[] cellsOf(ref const Span span) const
    {
        import log_algebra.table : NoValue;

        const ofLog = span.log in byRecord;
        const both = ofLog is null || span.count == 0 ? null : cast(uint) span.from in *ofLog;
        if (both is null)
        {
            auto none = new Cell[fields.length];
            none[] = Cell(NoValue());
            return none;
        }
        const closing = span.block.status == SpanStatus.orphanClose; // its first record is the closing one
        return (closing ? (*both)[fields.length .. $] : (*both)[0 .. fields.length]).dup;
    }
}

// The keys of the first records of the spans of `s` by `key`, each log read once (rowsOf)
private SpanKeys spanKeys(LogSources logs, const SpanSet s, const Key key)
{
    import log_algebra.cells : keyCells;
    import log_algebra.core_error : badArgument;
    import K = log_algebra.key;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.table : Cell, NoValue;
    import log_core.column_key : KeyBytes;
    import log_core.log_message : LogMessage;
    import std.exception : assumeUnique;

    enum op = "durations";
    SpanKeys keys;
    bool hasFields;
    foreach (ref spansReading; s.readings)
    {
        const log = spansReading.log.log;
        auto source = logs.of(log, op);
        const compiled = K.compile(key, source.columns, source.reading.clock, op);
        const fields = compiled.fields;
        if (hasFields && fields != keys.fields)
            throw badArgument(op, "the columns of the key are of other kinds in the logs of the spans",
                "take the durations of the spans of each log apart");
        keys.fields = fields;
        hasFields = true;
        LogReading reading;
        s.readingOf(log, source.reading.clock, reading);
        uint[] firsts;
        foreach (ref span; s.ofLog(log).spans)
            if (span.count && span.from < reading.snapshot)
                firsts ~= cast(uint) span.from;
        const width = fields.length;
        // A row: the cells of the key as an opening record, then as a closing one; no value for
        // a role it has no key in. Called on the threads of the fold: a buffer of each thread
        immutable(Cell)[] rowOf(ref const(LogMessage!wchar) msg)
        {
            static KeyBytes bytes;
            auto row = new Cell[2 * width];
            row[] = Cell(NoValue());
            if (compiled.openBytes(msg, bytes))
                row[0 .. width] = keyCells(bytes.bytes);
            if (compiled.closeBytes(msg, bytes))
                row[width .. $] = keyCells(bytes.bytes);
            return assumeUnique(row);
        }

        immutable(Cell)[][uint] ofLog;
        const firstRecords = ComputedRecords(reading, RecordNumbers.of(firsts));
        foreach (ref row; source.rowsOf(firstRecords, &rowOf, op))
            ofLog[row.record] = row.cells;
        keys.caveats = keys.caveats.join(Caveats.losing(firstRecords, source.reading));
        keys.byRecord[log] = ofLog;
    }
    return keys;
}

//! @returns the spans of `s` that share a time with a span of `t` (any logs, on the common
//!   axis by the clocks of the evaluation; bounds included); spans without time are in none.
//!   Marked for every pair of a log of `s` and a log of `t` of clocks not aligned, none found too: that none
//!   relates may be the clocks alone
//! @throws CoreException: badArgument for spans of a log without a time column; logClosed, cancelled (LogSources.of)
Caveated!SpanSet overlapping(LogSources logs, const Caveated!SpanSet s, const Caveated!SpanSet t)
{
    import R = log_algebra.span_relations;

    return related("overlapping", logs, s, t, &R.overlapping);
}

//! @returns the spans of `s` within which a span of `t` lies; ditto
Caveated!SpanSet containing(LogSources logs, const Caveated!SpanSet s, const Caveated!SpanSet t)
{
    import R = log_algebra.span_relations;

    return related("containing", logs, s, t, &R.containing);
}

//! @returns the spans of `s` that lie within a span of `t`; ditto
Caveated!SpanSet during(LogSources logs, const Caveated!SpanSet s, const Caveated!SpanSet t)
{
    import R = log_algebra.span_relations;

    return related("during", logs, s, t, &R.during);
}

private Caveated!SpanSet related(string op, LogSources logs, const Caveated!SpanSet s, const Caveated!SpanSet t,
    ptrdiff_t[] function(const(TimeInterval)[], const(TimeInterval)[]) pure nothrow relation)
{
    import log_algebra.log_ref : LogReading;
    import log_algebra.spans : noTime;

    const ss = s.value, ts = t.value;
    LogReading[DocumentId] now; // the reading of each log by the evaluation: its clock
    foreach (set; [ss, ts])
        foreach (ref made; set.readings)
            if (made.log.log !in now)
                now[made.log.log] = timedReading(logs, made.log.log, op);

    // The spans with a time, on the common axis, and where they are in their set
    void onAxis(const SpanSet set, out TimeInterval[] intervals, out size_t[] at)
    {
        foreach (i, ref span; set.spans)
            if (span.time.known)
            {
                intervals ~= axisTime(span, now[span.log].clock);
                at ~= i;
            }
    }

    TimeInterval[] sTimes, tTimes;
    size_t[] sAt, tAt;
    onAxis(ss, sTimes, sAt);
    onAxis(ts, tTimes, tAt);
    const witness = relation(sTimes, tTimes);
    Span[] kept;
    foreach (i, w; witness)
        if (w >= 0)
            kept ~= ss.spans[sAt[i]];
    // Every pair of a log of s and a log of t of clocks not aligned: the relation may rest on any span of t,
    // whichever was the witness, and a span of s related to none may be so by the clocks alone
    Caveats caveats = s.caveats.join(t.caveats);
    foreach (ref mine; ss.readings)
        foreach (ref other; ts.readings)
            caveats = caveats.join(Caveats.relating(now[mine.log.log], now[other.log.log]));
    return Caveated!SpanSet(ss.withSpans(kept), caveats);
}

// The reading of the log `log` by the evaluation, for the operation `op` over the times of its spans
// @throws CoreException: badArgument for a log without a time column (its spans have no time: none would relate);
//   as LogSources.of
private imported!"log_algebra.log_ref".LogReading timedReading(LogSources logs, DocumentId log, string op)
{
    import log_algebra.core_error : badArgument;
    import log_core.column_lookup : firstTimeColumn;

    auto source = logs.of(log, op);
    if (firstTimeColumn(source.columns) < 0)
        throw badArgument(op, "the log has no time column", "relate by time only spans of logs with a Time column");
    return source.reading;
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

    private Interval[] recordsOf(const Caveated!SpanSet set)
    {
        Interval[] all;
        foreach (ref span; set.value.spans)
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
    assert(s.value.spans[0].block.depth == 0 && s.value.spans[1].block.depth == 1
        && s.value.spans[2].block.status == SpanStatus.orphanClose);
    assert(s.value.spans[0].time.start == 1 * second && s.value.spans[0].time.end == 4 * second);
    assert(s.caveats.empty);
}

@("blocks: the openings and the closings are marked in one scan of the base")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB", "5 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(recordsOf(s) == [Interval(0, 3), Interval(1, 2), Interval(4, 4)], "the same blocks as ever");
    assert(t.progress.positions == 5, "each record read once, not once for each of the two filters");
}

@("blocks: by an extracted key in one scan: a closing alone first, a record of both filters closes first")
unittest
{
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import utils.portable_regex : PortableRegex;

    // Record 0 closes key 9 that was never opened, so its key comes before any opening one in the
    // numbers of the table; record 4 matches both: it closes key 1 (a closing first) and opens
    // nothing, so "end 5" after it is a closing alone
    auto t = TestEvaluation([one: storeOf(new TestSource("end 9\nstart 1\nstart 2\nend 2\nend 1 start 5\nend 5\n"))]);
    const open = Predicate.condition("payload", Check.Contains, ModelValue("start"));
    const close = Predicate.condition("payload", Check.Contains, ModelValue("end"));
    const key = Key.byExtract(PortableRegex.parse(`start (\d+)`), PortableRegex.parse(`end (\d+)`), 1);
    const s = blocks(t.evaluation, all(t.evaluation, one), open, close, key);
    assert(recordsOf(s) == [Interval(0, 0), Interval(1, 4), Interval(2, 3), Interval(5, 5)]);
    assert(s.value.spans[0].block.status == SpanStatus.orphanClose, "key 9: a closing alone");
    assert(s.value.spans[1].block.status == SpanStatus.closed && s.value.spans[2].block.status == SpanStatus.closed,
        "keys 1 and 2 closed by their own closings");
    assert(s.value.spans[3].block.status == SpanStatus.orphanClose, "key 5 was never opened");
    assert(t.progress.positions == 6, "each record read once");
}

@("blocks: an opening never closed lasts to the last record of the base, its end the time of that record")
unittest
{
    import log_algebra.operations : numbers;

    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 CC", "3 can0 CC", "4 can0 CC"])]);
    const s = blocks(t.evaluation, numbers(all(t.evaluation, one), 0, 3), data("AA"), data("BB"));
    assert(recordsOf(s) == [Interval(0, 2)] && s.value.spans[0].block.status == SpanStatus.unclosed);
    assert(s.value.spans[0].time.end == 3 * second && !s.caveats.undecided, "a log not growing: decided");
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
    assert(recordsOf(s) == [Interval(0, 2), Interval(1, 3)], "each closing closes the opening of its channel");
    assert(s.value.key.kind == KeyKind.columns && s.value.key.columns == ["channel"], "the key it was made by");
}

@("blocks: longer than maxSpan, over the limit; maxSpan on a log without time, or negative, a wrong argument")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "9 can0 BB", "10 can0 AA", "11 can0 BB"]), two: storeOf(5)]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"), Key.none, Elapsed(5 * second));
    assert(s.value.spans[0].block.status == SpanStatus.overLimit && s.value.spans[1].block.status == SpanStatus.closed);
    const plain = Predicate.condition("payload", Check.Contains, ModelValue("seven"));
    const timeless = blocks(t.evaluation, all(t.evaluation, two), plain, plain);
    assert(timeless.value.length > 0, "blocks need no time");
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
    private Caveated!SpanSet everyStatus(ref TestEvaluation t)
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
    assert(recordsOf(unclosed(s)) == [Interval(7, 7)] && unclosed(s).value.readings == s.value.readings);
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
    assert(atDepth(s, 0, 0).value.length == s.value.length - 1);
}

@("starts: the first records of the spans of a log, read by the clock of the evaluation")
unittest
{
    import log_algebra.operations : intersect;

    auto store = frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB"]);
    auto t = TestEvaluation([one: store, two: storeOf(3)]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(starts(t.evaluation, s, one).value.numbers.array == [0, 1]);
    assert(starts(t.evaluation, s, two).value.numbers.empty, "no spans of that log");
    auto later = TestEvaluation([one: store]);
    later.logs.clocks[one] = LogClock(TimeKind.None, 7 * second, true);
    const firsts = starts(later.evaluation, s, one);
    assert(intersect(firsts, all(later.evaluation, one)).value.numbers.array == [0, 1],
        "spans hold under another clock");
}

@("ends: the last records of the spans of a log")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(ends(t.evaluation, s, one).value.numbers.array == [2, 3]);
}

@("starts, ends, durations: a span of none has no first or last record, nor the cells of a key")
unittest
{
    import std.sumtype : match;

    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can1 AA", "3 can0 BB", "4 can1 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"), Key.byColumns(["channel"]));
    const none = Caveated!SpanSet(s.value.withSpans(s.value.spans ~ [Span(log: one, from: 0, to: 0), Span(log: one, from: 3, to: 3)]), s.caveats);
    assert(starts(t.evaluation, none, one).value.numbers.array == [0, 1], "the first of none would be its place");
    assert(ends(t.evaluation, none, one).value.numbers.array == [2, 3], "the last of none would be before it");
    const table = durations(t.evaluation, none).value;
    long length(size_t row) => table.cell(row, table.fieldIndex("to")).match!((long v) => v, _ => -1)
        - table.cell(row, table.fieldIndex("from")).match!((long v) => v, _ => -1);
    assert(table.rowCount == 4 && length(1) == 0 && length(3) == 0);
    assert(textsOf(table, "values.channel") == ["can0", "-", "can1", "-"], "no record to read a key from");
}

@("durations: a row a span: its log, from, to, startTime on the common axis, durationMs, status, depth")
unittest
{
    import log_algebra.table : Cell;
    import std.sumtype : match;

    auto t = TestEvaluation([one: frames(["1 can0 AA", "4 can0 BB", "6 can0 BB"])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    const table = durations(t.evaluation, blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"))).value;
    long number(size_t row, string field) => table.cell(row, table.fieldIndex(field)).match!((long v) => v, _ => -1);
    string text(size_t row, string field) => table.cell(row, table.fieldIndex(field)).match!((string v) => v, _ => null);
    assert(table.rowCount == 2);
    assert(number(0, "log") == 1 && number(0, "from") == 0 && number(0, "to") == 2);
    assert(number(0, "startTime") == 101 * second && number(0, "durationMs") == 3 * second);
    assert(text(0, "status") == "closed" && number(0, "depth") == 0);
    assert(text(1, "status") == "orphanClose" && number(1, "durationMs") == 0);
}

version (unittest)
{
    // Blocks [10,20] [30,35] of log one, [12,15] [33,50] of log two
    private void twoLogs(ref TestEvaluation t, out Caveated!SpanSet s, out Caveated!SpanSet u)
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
    Caveated!SpanSet s, u;
    twoLogs(t, s, u);
    assert(recordsOf(overlapping(t.evaluation, s, u)) == [Interval(0, 1), Interval(2, 3)]);
    assert(overlapping(t.evaluation, s, u).caveats.empty, "both UTC");
}

@("containing: spans of s a span of t lies within")
unittest
{
    auto t = TestEvaluation(twoLogStores);
    Caveated!SpanSet s, u;
    twoLogs(t, s, u);
    assert(recordsOf(containing(t.evaluation, s, u)) == [Interval(0, 1)]);
}

@("during: spans of s that lie within a span of t")
unittest
{
    auto t = TestEvaluation(twoLogStores);
    Caveated!SpanSet s, u;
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

@("overlapping: a span from its first time to its last, its window's microsecond past it not its own")
unittest
{
    auto t = TestEvaluation([one: frames(["10 can0 AA", "20 can0 BB"]), two: frames(["20 can0 AA", "30 can0 BB"])]);
    t.logs.clocks[two] = LogClock(TimeKind.None, 500, true); // half a microsecond after the end of the span of one
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    const u = blocks(t.evaluation, all(t.evaluation, two), data("AA"), data("BB"));
    assert(recordsOf(overlapping(t.evaluation, s, u)).length == 0);
}

@("blocks: on a growing log, a block still open is undecided, whatever the base")
unittest
{
    import log_algebra.operations : numbers;

    auto source = new TestSource;
    auto store = frames(["1 can0 AA", "2 can0 CC", "3 can0 CC"], source);
    source.complete(false);
    auto t = TestEvaluation([one: store]);
    const s = blocks(t.evaluation, numbers(all(t.evaluation, one), 0, 2), data("AA"), data("BB"));
    assert(s.caveats.undecided, "the next records may close it");
}

@("blocks: the end of an unclosed block whose last record has no time: the last time before it")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto t = TestEvaluation([one: storeOf(new TestSource("(1.000000) can0 123#AA\n(2.000000) can0 123#CC\nno time\n"),
        new CandumpFormat())]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(s.value.spans[0].records == Interval(0, 2) && s.value.spans[0].time.end == 2 * second);
}

@("blocks: a closing earlier in time than its opening: the least and the most of their times; durations not negative")
unittest
{
    import log_algebra.table : Cell;
    import std.sumtype : match;

    auto t = TestEvaluation([one: frames(["50 can0 AA", "30 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(s.value.spans[0].time.start == 30 * second && s.value.spans[0].time.end == 50 * second);
    const table = durations(t.evaluation, s).value;
    assert(table.cell(0, table.fieldIndex("durationMs")).match!((long v) => v, _ => -1) == 20 * second);
}

@("gapRuns: on a growing log, its runs may go on: undecided, whatever the set")
unittest
{
    import log_algebra.operations : numbers;

    auto source = new TestSource;
    auto store = frames(["1 can0 AA", "2 can0 AA", "3 can0 CC"], source);
    source.complete(false);
    auto t = TestEvaluation([one: store]);
    assert(gapRuns(t.evaluation, numbers(all(t.evaluation, one), 0, 2), Elapsed(5 * second)).caveats.undecided);
    auto loaded = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AA"])]);
    assert(!gapRuns(loaded.evaluation, all(loaded.evaluation, one), Elapsed(5 * second)).caveats.undecided);
}

@("overlapping: every pair of logs of s and of t of clocks not aligned marked, whichever span related")
unittest
{
    auto t = TestEvaluation([one: frames(["10 can0 AA", "20 can0 BB"]), two: frames(["12 can0 AA", "15 can0 BB"]),
        DocumentId(3): frames(["100 can0 AA", "200 can0 BB"])]);
    t.logs.clocks[DocumentId(3)] = LogClock(TimeKind.Local);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    import log_algebra.spans : Span;

    const u2 = blocks(t.evaluation, all(t.evaluation, two), data("AA"), data("BB"));
    const u3 = blocks(t.evaluation, all(t.evaluation, DocumentId(3)), data("AA"), data("BB"));
    Span[] both = u2.value.spans.dup ~ u3.value.spans.dup;
    const u = Caveated!SpanSet(SpanSet.of(both, u2.value.readings ~ u3.value.readings, Key.none));
    const found = overlapping(t.evaluation, s, u);
    assert(recordsOf(found) == [Interval(0, 1)] && found.caveats.unaligned == [one, DocumentId(3)]);
}

@("overlapping, containing, during: none found, still marked for the logs of clocks not aligned")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 11]), two: canStore([3610, 3611])]);
    t.logs.clocks[two] = LogClock(TimeKind.Local); // an hour ahead, no zone given
    const s = gapRuns(t.evaluation, all(t.evaluation, one), Elapsed(5 * second));
    const u = gapRuns(t.evaluation, all(t.evaluation, two), Elapsed(5 * second));
    foreach (found; [overlapping(t.evaluation, s, u), containing(t.evaluation, s, u), during(t.evaluation, s, u)])
        assert(found.value.length == 0 && found.caveats.unaligned == [one, two]);
    assert(overlapping(t.evaluation, s, s).caveats.empty, "one log");
}

@("overlapping, spanWindows: spans of a log without a time column are a wrong argument")
unittest
{
    auto t = TestEvaluation([one: storeOf(3), two: canStore([10, 11])]);
    const timeless = blocks(t.evaluation, all(t.evaluation, one), Predicate.condition("payload", Check.Contains, ModelValue("0")),
        Predicate.condition("payload", Check.Contains, ModelValue("1")));
    const timed = gapRuns(t.evaluation, all(t.evaluation, two), Elapsed(5 * second));
    assert(timeless.value.length == 1);
    foreach (e; [errorOf(overlapping(t.evaluation, timeless, timed)), errorOf(overlapping(t.evaluation, timed, timeless))])
        assert(e.error.kind == CoreErrorKind.badArgument && e.error.where == "overlapping" && e.error.hint.length);
    const e = errorOf(spanWindows(t.evaluation, timeless));
    assert(e.error.kind == CoreErrorKind.badArgument && e.error.where == "windows");
}

@("blocks: a record both an opening and a closing, found by the one scan with two filters, closes a block or opens one")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 AABB", "3 can0 AABB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(recordsOf(s) == [Interval(0, 1), Interval(2, 2)]);
    assert(s.value.spans[0].block.status == SpanStatus.closed && s.value.spans[1].block.status == SpanStatus.unclosed);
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
    span.from = 0;
    span.to = 1;
    span.time.start = long.min + 1;
    span.time.end = long.max;
    const spans = Caveated!SpanSet(SpanSet.of([span], [all(t.evaluation, one).value.reading], Key.none));
    const table = durations(t.evaluation, spans).value;
    assert(table.cell(0, table.fieldIndex("durationMs")).match!((long v) => v, _ => -1) == long.max);
}


@("durations: the caveats of its spans go on")
unittest
{
    auto source = new TestSource;
    auto store = frames(["1 can0 AA", "2 can0 CC"], source);
    source.complete(false);
    auto t = TestEvaluation([one: store]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(s.caveats.undecided);
    assert(durations(t.evaluation, s).caveats == s.caveats, "the spans' undecided is the table's");
}

version (unittest)
{
    // The cells of the field `field` of `table` as text: "-" no value
    private string[] textsOf(const Table table, string field)
    {
        import log_algebra.table : NoValue;
        import std.sumtype : match;

        const at = table.fieldIndex(field);
        assert(at >= 0, "no field " ~ field);
        string[] texts;
        foreach (row; 0 .. table.rowCount)
            texts ~= table.cell(row, at).match!((string s) => s, (NoValue _) => "-", _ => "?");
        return texts;
    }
}

@("durations: with the key of the blocks, its cells read from the first record of each span, as groupBy has them")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can1 AA", "3 can0 BB", "4 can1 BB"])]);
    const key = Key.byColumns(["channel"]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"), key);
    const table = durations(t.evaluation, s).value;
    assert(table.fieldIndex("values.channel") == table.fields.length - 1, "the key last");
    assert(textsOf(table, "values.channel") == ["can0", "can1"]);
    assert(textsOf(durations(t.evaluation, atDepth(s, 0, 0)).value, "values.channel") == ["can0", "can1"],
        "spans picked keep the key of their set");
    const unkeyed = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(durations(t.evaluation, unkeyed).value.fieldIndex("values.channel") < 0, "no key, no field of it");
}

@("durations: of runs by gaps with a key, the key of the opening role of their first records")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can1 AA", "30 can0 AA"])]);
    const s = gapRuns(t.evaluation, all(t.evaluation, one), Elapsed(5 * second), Key.byColumns(["channel"]));
    assert(textsOf(durations(t.evaluation, s).value, "values.channel") == ["can0", "can1", "can0"]);
}

@("durations: a key extracted, a closing alone read by the closing expression")
unittest
{
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import utils.portable_regex : PortableRegex;

    auto t = TestEvaluation([one: storeOf(new TestSource("start 42\nend 42\nend 7\n"))]);
    const open = Predicate.condition("payload", Check.Contains, ModelValue("start"));
    const close = Predicate.condition("payload", Check.Contains, ModelValue("end"));
    const key = Key.byExtract(PortableRegex.parse(`start (\d+)`), PortableRegex.parse(`end (\d+)`), 1);
    const s = blocks(t.evaluation, all(t.evaluation, one), open, close, key);
    assert(s.value.spans[1].block.status == SpanStatus.orphanClose);
    assert(textsOf(durations(t.evaluation, s).value, "value") == ["42", "7"]);
}

@("durations: spans of two logs, one of which can't take the key: a wrong argument")
unittest
{
    import log_algebra.log_ref : LogRef;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    // "channel": a column of candump, none of plain text
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 BB"]), two: storeOf(new TestSource("AA\nBB\n"))]);
    const s1 = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    const plain = Predicate.condition("payload", Check.Contains, ModelValue("AA"));
    const s2 = blocks(t.evaluation, all(t.evaluation, two), plain, plain);
    const both = Caveated!SpanSet(SpanSet.of(s1.value.spans ~ s2.value.spans, s1.value.readings ~ s2.value.readings,
        Key.byColumns(["channel"])));
    assert(errorOf(durations(t.evaluation, both)).error.kind == CoreErrorKind.badArgument);
}

version (unittest)
{
    // Frames 0 to 5 over a ring: a block of 0 to 2, then one of 3 to 4; and what an evaluation made
    // of all of them before the first one went
    private struct TrimmedFrames
    {
        RecordStore store;
        Caveated!ComputedRecords every;
        Caveated!SpanSet spans;

        static TrimmedFrames of()
        {
            import domain.index.test_store : ringStore;
            import formats.can.candump : CandumpFormat;

            TrimmedFrames f;
            f.store = ringStore("(1.000000) can0 123#AA\n(2.000000) can0 123#CC\n(3.000000) can0 123#BB\n"
                ~ "(14.000000) can0 123#AA\n(15.000000) can0 123#BB\n(16.000000) can0 123#CC\n", new CandumpFormat());
            {
                auto early = TestEvaluation([one: f.store]);
                f.every = all(early.evaluation, one);
                f.spans = blocks(early.evaluation, f.every, data("AA"), data("BB"), Key.byColumns(["channel"]));
            }
            assert(recordsOf(f.spans) == [Interval(0, 2), Interval(3, 4)] && f.spans.caveats.empty);
            f.store.trim(f.store.records.offsetOf(1));
            assert(f.store.first == 1);
            return f;
        }
    }
}

@("blocks, gapRuns: of a log whose head went, marked: a closing may be alone, a run cut; so of a set made before")
unittest
{
    auto f = TrimmedFrames.of();
    auto t = TestEvaluation([one: f.store]);
    foreach (base; [all(t.evaluation, one), f.every])
    {
        const s = blocks(t.evaluation, base, data("AA"), data("BB"));
        assert(recordsOf(s) == [Interval(2, 2), Interval(3, 4)]);
        assert(s.value.spans[0].block.status == SpanStatus.orphanClose && s.caveats.trimmed == [one]);
        const runs = gapRuns(t.evaluation, base, Elapsed(5 * second));
        assert(recordsOf(runs) == [Interval(1, 2), Interval(3, 5)] && runs.caveats.trimmed == [one]);
    }
}

@("starts, ends: the records left of spans made before the head of their log went, marked if one is gone")
unittest
{
    auto f = TrimmedFrames.of();
    auto t = TestEvaluation([one: f.store]);
    const first = starts(t.evaluation, f.spans, one), last = ends(t.evaluation, f.spans, one);
    assert(first.value.numbers.array == [3] && first.value.reading.first == 1 && first.caveats.trimmed == [one]);
    assert(last.value.numbers.array == [2, 4] && last.caveats.empty);
}

@("durations: a span whose first record is gone has its time, no key: marked")
unittest
{
    import log_algebra.table : Cell, NoValue;
    import std.sumtype : match;

    auto f = TrimmedFrames.of();
    auto t = TestEvaluation([one: f.store]);
    const made = durations(t.evaluation, f.spans);
    const table = made.value;
    const key = table.fields.length - 1;
    assert(table.rowCount == 2 && made.caveats.trimmed == [one]);
    assert(table.cell(0, table.fieldIndex("durationMs")).match!((long v) => v, _ => -1) == 2 * second);
    assert(table.cell(0, key).match!((NoValue _) => true, _ => false));
    assert(table.cell(1, key).match!((string v) => v, _ => "") == "can0");
}

@("blocks: none found, the set still of the log of its base")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 BB"])]);
    const none = blocks(t.evaluation, all(t.evaluation, one), data("CC"), data("DD"));
    assert(none.value.length == 0 && none.value.readings.length == 1 && none.value.readings[0].log.log == one);
}

@("unclosed: none picked, the set still of the log of its spans")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 BB"])]);
    const open = unclosed(blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB")));
    assert(open.value.length == 0 && open.value.readings.length == 1 && open.value.readings[0].log.log == one);
}

@("slice: the spans of a set at positions [from, to), as an array's slice, its key and log kept")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 BB", "3 can0 AA", "4 can0 BB", "5 can0 AA",
        "6 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(recordsOf(slice(s, 1, 2)) == [Interval(2, 3)]);
    assert(recordsOf(slice(s, 1, 9)) == [Interval(2, 3), Interval(4, 5)], "to its end");
    const none = slice(s, 2, 1);
    assert(none.value.length == 0 && none.value.readings[0].log.log == one, "to before from: none, of its log");
}

@("sliceByCount: count spans of a set from a position, fewer at its end, its key and log kept")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can0 BB", "3 can0 AA", "4 can0 BB", "5 can0 AA",
        "6 can0 BB"])]);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    assert(recordsOf(sliceByCount(s, 1, 1)) == [Interval(2, 3)]);
    assert(recordsOf(sliceByCount(s, 2, 5)) == [Interval(4, 5)]);
    const past = sliceByCount(s, 7, 1);
    assert(past.value.length == 0 && past.value.readings[0].log.log == one, "past the end: none, of its log");
}

@("durations: of a log of a time since boot, start a duration since boot, not a date")
unittest
{
    import formats.dmesg : DmesgFormat;
    import log_algebra.table : CellType;
    import std.sumtype : match;

    auto dmesg = storeOf(new TestSource("[    1.500000] usb 1-1: new device\n[    2.250000] eth0: link up\n"),
        new DmesgFormat(DmesgFormat.Variant.Monotonic));
    auto t = TestEvaluation([one: dmesg]);
    const table = durations(t.evaluation, gapRuns(t.evaluation, all(t.evaluation, one), Elapsed(10 * second))).value;
    const start = table.fieldIndex("startTime");
    assert(table.fields[start].type == CellType.duration);
    assert(table.cell(0, start).match!((long v) => v, _ => -1) == 1_500_000_000);
}

@("spanWindows: a window a span with a time, on the common axis by the clock of its log, made by it")
unittest
{
    auto t = TestEvaluation([one: frames(["10 can0 AA", "20 can0 BB", "15 can0 AA", "30 can0 BB", "40 can0 AA",
        "41 can0 BB", "50 can0 BB"])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    const s = blocks(t.evaluation, all(t.evaluation, one), data("AA"), data("BB"));
    const w = spanWindows(t.evaluation, s);
    assert(w.value.intervals == [TimeWindows.through(110 * second, 130 * second),
        TimeWindows.through(140 * second, 141 * second), TimeWindows.through(150 * second, 150 * second)],
        "overlapping ones joined; a closing alone its time");
    assert(w.value.sources.length == 1 && w.value.sources[0].clock.offset == 100 * second, "the clock they are made by");
}
