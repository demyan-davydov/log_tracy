//! The operations of the record sets by time, run at once (log_algebra/operations for the
//! rest): the records of a set in a span of time (range), windows of time (window, around)
//! and the records of a log within them (within), the neighbours in time of the records of
//! a set among those of another set of any log (precededBy, followedBy, notPrecededBy,
//! notFollowedBy, with "undecided" on a growing log), the offsets of the clocks of two logs
//! (clockOffsets). Times are on the common axis of the evaluation (log_algebra/clock): a log's
//! own time plus the offset of its clock. A result that related logs of clocks not aligned is
//! marked (log_algebra/caveats), as is one of a set that lost records with the head of its log;
//! a record without a time is never in a result by time.
module log_algebra.time_operations;

import log_algebra.caveats : Caveated, Caveats, caveatsBy;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.clock : LogClock;
import log_algebra.log_source : Direction, LogSources, TimedRecord;
import log_algebra.table : Table;
import domain.time_search : TimeInterval;
import log_algebra.time_windows : TimeWindows;
import log_algebra.value : Elapsed, Moment;

//! Which records of a set a neighbourhood gives: those it decided, or those it couldn't yet
//! (a growing log)
enum Verdict
{
    yes, //!< the records with (precededBy, followedBy) or without (notPrecededBy, notFollowedBy) a neighbour
    undecided, //!< the records whose window of time a growing log hasn't passed yet, no neighbour found
}

//! @returns the records of `base` with a time in [from, to) of the common axis
//! @throws CoreException: badArgument for `to` not after `from` or a log without a time column;
//!   logClosed; cancelled
Caveated!ComputedRecords range(LogSources logs, const Caveated!ComputedRecords base, Moment from, Moment to)
{
    import log_algebra.core_error : badArgument;

    if (from.ns >= to.ns)
        throw badArgument("range", "to is not after from: [from, to), to excluded", "give the earlier time first");
    auto source = logs.of(base.value.reading.log.log, "range");
    const clock = source.reading.clock;
    const span = TimeWindows.upTo(from.ns, to.ns);
    return Caveated!ComputedRecords(source.inTimes(base.value, [TimeInterval(clock.ofAxis(span.first),
        clock.ofAxis(span.last))], "range"), caveatsBy(base, source.reading));
}

//! @returns the window of time [from, to) of the common axis
//! @throws CoreException (badArgument) for `to` not after `from`
Caveated!TimeWindows window(Moment from, Moment to)
{
    import log_algebra.core_error : badArgument;

    if (from.ns >= to.ns)
        throw badArgument("window", "to is not after from: [from, to), to excluded", "give the earlier time first");
    return Caveated!TimeWindows(TimeWindows.of([TimeWindows.upTo(from.ns, to.ns)]));
}

//! @returns the windows of time [t - before, t + after) around the time t of each record of `a`
//!   with one: a record as far as `before` before it in, as far as `after` after it not
//! @throws CoreException: badArgument for a negative duration, both 0 (a window of no time) or a
//!   log without a time column; logClosed; cancelled
Caveated!TimeWindows around(LogSources logs, const Caveated!ComputedRecords a, Elapsed before, Elapsed after)
{
    import log_algebra.core_error : badArgument;

    if (before.ns < 0 || after.ns < 0)
        throw badArgument("around", "a negative duration", "give durations of 0 or more");
    if (before.ns == 0 && after.ns == 0)
        throw badArgument("around", "a window of no time: [t - 0, t + 0)", "give a duration before or after above 0");
    auto source = logs.of(a.value.reading.log.log, "around");
    const clock = source.reading.clock;
    import log_algebra.clock : plus;

    const times = source.timesOf(a.value, "around");
    TimeInterval[] windows;
    windows.reserve(times.length);
    foreach (timed; times)
    {
        const t = clock.onAxis(timed.ns);
        const from = plus(t, -before.ns), end = plus(t, after.ns);
        if (from < end) // saturated both at an end of the axis: none
            windows ~= TimeWindows.upTo(from, end);
    }
    return Caveated!TimeWindows(TimeWindows.of(windows, [source.reading]), // the clock they were made by
        caveatsBy(a, source.reading));
}

//! @returns the records of `records` with a time within `windows`, by the clock of their log;
//!   marked for windows of logs of clocks not aligned with it, and for windows given laid on a log of a time
//!   since boot alone (Caveats.layingGiven)
//! @throws CoreException: badArgument for a log without a time column; logClosed, also for
//!   windows made by a clock of a log the evaluation reads by another one (their times no
//!   longer hold); cancelled. Windows of a log no longer open are taken as they are: they are
//!   times, and nobody can give that log another clock (one given before it was closed goes
//!   unnoticed). Of a log still open its clock is all that is asked (LogSources.outline): no
//!   snapshot of it is taken
Caveated!ComputedRecords within(LogSources logs, const Caveated!ComputedRecords records,
    const Caveated!TimeWindows windows)
{
    import log_algebra.core_error : CoreErrorKind, CoreException, logClosed;
    import log_algebra.clock : LogClock;

    foreach (ref made; windows.value.sources)
    {
        LogClock clock;
        try
            clock = logs.outline(made.log.log, "within").clock;
        catch (CoreException e)
        {
            if (e.error.kind != CoreErrorKind.logClosed)
                throw e;
            continue;
        }
        if (clock != made.clock)
            throw logClosed("within", "the clock of log " ~ made.log.log.toString
                ~ " was set anew since the windows were found: their times no longer hold", "find them again");
    }
    auto source = logs.of(records.value.reading.log.log, "within");
    const reading = source.reading;
    const own = windows.value.inOwnTime(reading.clock);
    auto caveats = caveatsBy(records, reading).join(windows.caveats);
    foreach (ref made; windows.value.sources)
        caveats = caveats.join(Caveats.relating(made, reading));
    if (windows.value.given)
        caveats = caveats.join(Caveats.layingGiven(reading));
    return Caveated!ComputedRecords(source.inTimes(records.value, own, "within"), caveats);
}

//! @returns the records of `x` with a record of `y` (of any log) at most `dt` before them, a
//!   record not its own neighbour; with `which` undecided, those `y` may still get one: the
//!   log of `y` grows, or has records past the snapshot of `y`, and either its times are not
//!   known to go in order (its time summary) or its last time below that snapshot is not past
//!   their window. A result that left some undecided is marked
//! @throws CoreException: badArgument for a negative `dt` or a log without a time column;
//!   logClosed; cancelled
Caveated!ComputedRecords precededBy(LogSources logs, const Caveated!ComputedRecords x,
    const Caveated!ComputedRecords y, Elapsed dt,
    Verdict which = Verdict.yes)
{
    return neighbours(Neighbourhood.precededBy, logs, x, y, dt, which);
}

//! @returns the records of `x` with a record of `y` at most `dt` after them; ditto
Caveated!ComputedRecords followedBy(LogSources logs, const Caveated!ComputedRecords x,
    const Caveated!ComputedRecords y, Elapsed dt,
    Verdict which = Verdict.yes)
{
    return neighbours(Neighbourhood.followedBy, logs, x, y, dt, which);
}

//! @returns the records of `x` with a time and no record of `y` at most `dt` before them; ditto
Caveated!ComputedRecords notPrecededBy(LogSources logs, const Caveated!ComputedRecords x,
    const Caveated!ComputedRecords y, Elapsed dt,
    Verdict which = Verdict.yes)
{
    return neighbours(Neighbourhood.notPrecededBy, logs, x, y, dt, which);
}

//! @returns the records of `x` with a time and no record of `y` at most `dt` after them; ditto
Caveated!ComputedRecords notFollowedBy(LogSources logs, const Caveated!ComputedRecords x,
    const Caveated!ComputedRecords y, Elapsed dt,
    Verdict which = Verdict.yes)
{
    return neighbours(Neighbourhood.notFollowedBy, logs, x, y, dt, which);
}

// What a neighbourhood asks: its name is the operation of the script
private enum Neighbourhood
{
    precededBy,
    followedBy,
    notPrecededBy,
    notFollowedBy,
}

// How many records of y a record of x is worth narrowing y for: its window costs two searches of the
// time summary, one by one (LogSource.inTimes), a record of y a read of its time in parallel and its
// place in a sort. On a log of 9 M records and 5 threads the narrowing pays at about 55; with more
// threads, later (docs/experiments/2026-12-15-neighbours-narrowing.md)
private enum recordsAWindow = 64;

// The windows of the common axis where a record can be a neighbour of one of `xTimes` (their own
// times, read by `xClock`): [t - dt, t] (`before`) or [t, t + dt], saturated, kept as they are: `t`
// and `t ± dt` in, as neighbours judges them (TimeWindows.upTo(t - dt, t) would leave `t` out)
private TimeWindows neighbourWindows(const(TimedRecord)[] xTimes, in LogClock xClock, bool before, Elapsed dt)
{
    import log_algebra.clock : plus;

    auto intervals = new TimeInterval[xTimes.length];
    foreach (i, timed; xTimes)
    {
        const t = xClock.onAxis(timed.ns);
        intervals[i] = before ? TimeInterval(plus(t, -dt.ns), t) : TimeInterval(t, plus(t, dt.ns));
    }
    return TimeWindows.of(intervals);
}

// The neighbourhood `kind` of the records of `x` among those of `y`; of `y` only the records in the windows
// of `x` read when `x` is small for it (recordsAWindow) and its log in order
private Caveated!ComputedRecords neighbours(Neighbourhood kind, LogSources logs,
    const Caveated!ComputedRecords x, const Caveated!ComputedRecords y, Elapsed dt, Verdict which)
{
    import log_algebra.clock : plus;
    import log_algebra.core_error : badArgument;
    import log_algebra.computed_records : heldBy;
    import log_algebra.log_ref : mayGrow, sharedReading;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.time_join : byTime, nearestOf, TimePoint;
    import std.conv : to;
    import std.exception : assumeUnique;

    const op = kind.to!string;
    const before = kind == Neighbourhood.precededBy || kind == Neighbourhood.notPrecededBy;
    const without = kind == Neighbourhood.notPrecededBy || kind == Neighbourhood.notFollowedBy;
    if (dt.ns < 0)
        throw badArgument(op, "a negative duration", "give a duration of 0 or more");
    const xSet = x.value, ySet = y.value;
    auto xs = logs.of(xSet.reading.log.log, op), ys = logs.of(ySet.reading.log.log, op);
    const xRead = xs.reading, yRead = ys.reading;
    const xTimes = xs.timesOf(xSet, op);
    // Only the records of y in a window of a record of x can be its neighbour: y is narrowed to them
    // when x is small for the records of y the log still holds (those timesOf reads; the windows not
    // even made else) and the log of y is in order by its time summary: a window found by a search
    // of it, no record read (else the times of the records in the windows would be read twice, by the
    // narrowing and below). A narrowing only: the nearest in a window is the same; whether a window
    // is passed is judged below on the whole log of y
    const yHeld = heldBy(ySet.numbers, sharedReading(ySet.reading, yRead, op)).length;
    const near = xTimes.length * recordsAWindow <= yHeld && ys.inOrder(op)
        ? ys.inTimes(ySet, neighbourWindows(xTimes, xRead.clock, before, dt).inOwnTime(yRead.clock), op) : ySet;
    const yTimes = ys.timesOf(near, op);
    auto points = new TimePoint[yTimes.length];
    foreach (i, timed; yTimes)
        points[i] = TimePoint(yRead.clock.onAxis(timed.ns), yRead.log.log, timed.record);
    byTime(points);
    // y may get more records: the log grows, or has records past the snapshot of y (not judged).
    // A window is passed once the log got past its end, if its times go in order; out of
    // order (or not known to be in order), a later record may have any time
    const ySnapshot = ySet.reading.snapshot < yRead.snapshot ? ySet.reading.snapshot : yRead.snapshot;
    const yMayGrow = mayGrow(ySet.reading, yRead);
    const yInOrder = yMayGrow && ys.inOrder(op);
    long last;
    const hasLast = yInOrder && ys.edgeTime(ComputedRecords.allBelow(yRead, ySnapshot), Direction.backward, last, op);
    last = yRead.clock.onAxis(last);

    uint[] chosen;
    bool undecided;
    foreach (timed; xTimes)
    {
        const t = xRead.clock.onAxis(timed.ns);
        const n = nearestOf(TimePoint(t, xRead.log.log, timed.record), points);
        const found = before ? n.hasBefore && n.before >= plus(t, -dt.ns) : n.hasAfter && n.after <= plus(t, dt.ns);
        // The window is passed once the log of y, in order, got past its end: a record at the end may still come
        const end = before ? t : plus(t, dt.ns);
        if (!found && yMayGrow && (!hasLast || last <= end))
        {
            undecided = true;
            if (which == Verdict.undecided)
                chosen ~= timed.record;
        }
        else if (which == Verdict.yes && found != without)
            chosen ~= timed.record;
    }
    const reading = sharedReading(xSet.reading, xRead, op);
    const caveats = caveatsBy(x, xRead).join(caveatsBy(y, yRead)).join(Caveats.relating(xRead, yRead))
        .join(Caveats(null, undecided));
    return Caveated!ComputedRecords(ComputedRecords(reading, RecordNumbers.ofSorted(assumeUnique(chosen))), caveats);
}

//! @brief The offsets of the clocks of the logs of `a` and `b` by an event in both: for each
//! record of `a`, the record of `b` nearest in time, in their own times (no offset of a
//! clock applied); the differences (b less a). Of use when the event is rarer than the offset
//! (else the nearest record is another event's); a median near whole hours is a difference of
//! zones. The table has the caveats of `a` and `b` (records of theirs gone too), and not that of
//! clocks not aligned: it relates the logs by their own times, not by their clocks, and is what aligns them. Of logs whose
//! days or years are counted it has that caveat (Caveats.comparing): the offset may be of the count alone
//! @returns a table of one row: pairs (integer), median, q1, q3, min, max (durations; none
//!   without pairs)
//! @throws CoreException: badArgument for a log without a time column; logClosed; cancelled
Caveated!Table clockOffsets(LogSources logs, const Caveated!ComputedRecords a, const Caveated!ComputedRecords b)
{
    import log_algebra.table : Cell, CellType, Field, NoValue, TableBuilder;
    import log_algebra.time_join : byTime, nearestOf, TimePoint;
    import std.algorithm.sorting : sort;

    enum op = "clockOffsets";
    const aSet = a.value, bSet = b.value;
    auto as = logs.of(aSet.reading.log.log, op), bs = logs.of(bSet.reading.log.log, op);
    const bTimes = bs.timesOf(bSet, op);
    auto points = new TimePoint[bTimes.length];
    foreach (i, timed; bTimes)
        points[i] = TimePoint(timed.ns, bSet.reading.log.log, timed.record);
    byTime(points);
    long[] differences;
    foreach (timed; as.timesOf(aSet, op))
    {
        long difference;
        if (offsetTo(timed.ns, nearestOf(TimePoint(timed.ns, aSet.reading.log.log, timed.record), points), difference))
            differences ~= difference;
    }
    differences.sort();

    static immutable fields = [Field("pairs", CellType.integer), Field("median", CellType.duration),
        Field("q1", CellType.duration), Field("q3", CellType.duration), Field("min", CellType.duration),
        Field("max", CellType.duration)];
    auto builder = TableBuilder(fields);
    const d = differences;
    if (d.length == 0)
        builder.addRow([Cell(0L), Cell(NoValue()), Cell(NoValue()), Cell(NoValue()), Cell(NoValue()), Cell(NoValue())]);
    else
    {
        const half = d.length / 2; // the halves of Tukey's hinges: without the middle one of an odd count
        builder.addRow([Cell(cast(long) d.length), Cell(medianOf(d)), Cell(medianOf(d[0 .. d.length == 1 ? 1 : half])),
            Cell(medianOf(d[d.length == 1 ? 0 : d.length - half .. $])), Cell(d[0]), Cell(d[$ - 1])]);
    }
    return Caveated!Table(builder.build(), caveatsBy(a, as.reading).join(caveatsBy(b, bs.reading))
        .join(Caveats.comparing(as.reading, bs.reading)));
}

// The median of the sorted `d`, not empty: of an even count, the mean of the middle two
private long medianOf(const(long)[] d) pure nothrow @nogc
{
    const middle = d.length / 2;
    return d.length % 2 ? d[middle] : d[middle - 1] + (d[middle] - d[middle - 1]) / 2;
}

// The difference (the neighbour less `t`) to the nearer neighbour of `t` in `n`, the one before on a
// tie; false if it has none. Distances and difference saturated: times at the ends of long don't wrap
private bool offsetTo(long t, in imported!"log_algebra.time_join".Nearest n, out long difference) pure nothrow @nogc
{
    import log_algebra.clock : minus;

    if (n.hasBefore && (!n.hasAfter || minus(t, n.before) <= minus(n.after, t)))
        difference = minus(n.before, t);
    else if (n.hasAfter)
        difference = minus(n.after, t);
    else
        return false;
    return true;
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : canStore, noTime, storeOf, TestSource, canLines;
    import log_algebra.caveats : Caveats;
    import log_algebra.clock : LogClock;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.operations : all;
    import log_core.log_message : TimeKind;

    private enum long second = 1_000_000_000;
    private immutable one = DocumentId(1), two = DocumentId(2);

    private Moment at(double seconds)
    {
        return Moment(cast(long)(seconds * second));
    }

    private Elapsed lasting(double seconds)
    {
        return Elapsed(cast(long)(seconds * second));
    }

    private CoreException errorOf(T)(lazy T action)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        return e;
    }
}

@("range: the records of a base with a time in [from, to), those without one left out")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, noTime, 4, 4, 6, 7])]);
    const found = range(t.evaluation, all(t.evaluation, one), at(2), at(5));
    assert(found.value.numbers.array == [1, 3, 4] && found.caveats.empty);
    assert(range(t.evaluation, all(t.evaluation, one), at(2), at(4)).value.numbers.array == [1], "to excluded");
    foreach (to; [at(2), at(1)])
    {
        auto e = errorOf(range(t.evaluation, all(t.evaluation, one), at(2), to));
        assert(e.error.kind == CoreErrorKind.badArgument && e.error.where == "range");
    }
}

@("range: the span on the common axis, read in the log's own time by its clock")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, 3, 4, 5])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 3600 * second, true);
    assert(range(t.evaluation, all(t.evaluation, one), at(3602), at(3605)).value.numbers.array == [1, 2, 3]);
}

@("range: a log without a time column is a wrong argument")
unittest
{
    auto t = TestEvaluation([one: storeOf(5)]);
    auto e = errorOf(range(t.evaluation, all(t.evaluation, one), at(1), at(2)));
    assert(e.error.kind == CoreErrorKind.badArgument && e.error.where == "range");
}

@("window: one window [from, to) of the common axis; to not after from is a wrong argument")
unittest
{
    const w = window(at(1), at(2)).value;
    assert(w.intervals.length == 1 && w.intervals[0].first == 1 * second && TimeWindows.endOf(w.intervals[0]) == 2 * second);
    assert(w.sources.length == 0);
    assert(errorOf(window(at(2), at(1))).error.kind == CoreErrorKind.badArgument);
    assert(errorOf(window(at(2), at(2))).error.kind == CoreErrorKind.badArgument);
}

@("within: a window [from, to) takes in a record at from, not at to")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, 3])]);
    assert(within(t.evaluation, all(t.evaluation, one), window(at(1), at(3))).value.numbers.array == [0, 1]);
}

@("within: a window around a record is [t - before, t + after): a record as far as before in, as far as after not")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, 3, 4, 5]), two: canStore([3])]);
    const windows = around(t.evaluation, all(t.evaluation, two), lasting(2), lasting(2));
    assert(within(t.evaluation, all(t.evaluation, one), windows).value.numbers.array == [0, 1, 2, 3]);
    assert(TimeWindows.endOf(windows.value.intervals[0]) == 5 * second, "its end: the time after it");
}

@("around: a window around the time of each record with one; a negative duration is a wrong argument")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20, noTime, 30])]);
    const windows = around(t.evaluation, all(t.evaluation, one), lasting(1), lasting(2));
    assert(windows.value.intervals == [TimeWindows.upTo(9 * second, 12 * second),
        TimeWindows.upTo(19 * second, 22 * second), TimeWindows.upTo(29 * second, 32 * second)]);
    assert(windows.value.sources.length == 1 && windows.value.sources[0].log.log == one);
    assert(errorOf(around(t.evaluation, all(t.evaluation, one), lasting(-1), lasting(1))).error.kind
        == CoreErrorKind.badArgument);
    assert(errorOf(around(t.evaluation, all(t.evaluation, one), lasting(1), lasting(-1))).error.kind
        == CoreErrorKind.badArgument);
    assert(errorOf(around(t.evaluation, all(t.evaluation, one), lasting(0), lasting(0))).error.kind
        == CoreErrorKind.badArgument, "an empty window");
    assert(around(t.evaluation, all(t.evaluation, one), lasting(1), lasting(0)).value.intervals[0]
        == TimeWindows.upTo(9 * second, 10 * second), "none after: up to the record, not it");
}

@("around: a window saturated at the end of the axis, not wrapped")
unittest
{
    auto t = TestEvaluation([one: canStore([10])]);
    const windows = around(t.evaluation, all(t.evaluation, one), lasting(1), Elapsed(long.max));
    assert(windows.value.intervals == [TimeWindows.upTo(9 * second, long.max)]);
    assert(TimeWindows.endOf(windows.value.intervals[0]) == long.max);
}

@("within: the records of a log within the time around those of another")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20, noTime, 30]), two: canStore([8, 9, 11, 12, 19, 25, 31, 40])]);
    const windows = around(t.evaluation, all(t.evaluation, one), lasting(1), lasting(1));
    const found = within(t.evaluation, all(t.evaluation, two), windows);
    assert(found.value.numbers.array == [1, 4] && found.caveats.empty, "both UTC: aligned; 11, 21, 31 past them");
    assert(within(t.evaluation, all(t.evaluation, one), window(at(15), at(35))).value.numbers.array == [1, 3]);
}

@("within: windows of a log laid on another by clocks not aligned: marked; by the clocks' offsets")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20]), two: canStore([3609, 3611, 3619, 3625])]);
    t.logs.clocks[two] = LogClock(TimeKind.Local, -3600 * second);
    const found = within(t.evaluation, all(t.evaluation, two), around(t.evaluation, all(t.evaluation, one), lasting(1),
        lasting(1)));
    assert(found.value.numbers.array == [0, 2]);
    assert(found.caveats.unaligned == [one, two]);
}

@("within: a window given laid on a log of a time since boot alone: marked, dates are no times of it")
unittest
{
    import formats.dmesg : DmesgFormat;

    auto dmesg = storeOf(new TestSource("[    1.500000] usb 1-1: new device\n[    2.250000] eth0: link up\n"),
        new DmesgFormat(DmesgFormat.Variant.Monotonic));
    auto t = TestEvaluation([one: dmesg, two: canStore([1, 2])]);
    const found = within(t.evaluation, all(t.evaluation, one), window(at(2), at(3)));
    assert(found.value.numbers.array == [1] && found.caveats.givenSinceBoot == [one] && found.caveats.unaligned.length == 0);
    assert(within(t.evaluation, all(t.evaluation, one), around(t.evaluation, all(t.evaluation, one), lasting(1), lasting(1)))
        .caveats.empty, "its own windows");
    assert(within(t.evaluation, all(t.evaluation, two), window(at(2), at(3))).caveats.empty, "a log of dates");
}

@("within: windows made by a clock of a log set anew since are of a log closed")
unittest
{
    auto made = TestEvaluation([one: canStore([10, 20]), two: canStore([9, 11])]);
    const windows = around(made.evaluation, all(made.evaluation, one), lasting(1), lasting(1));
    auto later = TestEvaluation([one: canStore([10, 20]), two: canStore([9, 11])]);
    later.logs.clocks[one] = LogClock(TimeKind.None, 3600 * second, true);
    auto e = errorOf(within(later.evaluation, all(later.evaluation, two), windows));
    assert(e.error.kind == CoreErrorKind.logClosed && e.error.where == "within");
    assert(within(made.evaluation, all(made.evaluation, two), windows).value.numbers.array == [0]);
}

@("within: windows of a log no longer open still hold: no one can set its clock anew")
unittest
{
    auto made = TestEvaluation([one: canStore([10, 20]), two: canStore([9, 11])]);
    const windows = around(made.evaluation, all(made.evaluation, one), lasting(1), lasting(1));
    auto later = TestEvaluation([two: canStore([9, 11])]);
    assert(within(later.evaluation, all(later.evaluation, two), windows).value.numbers.array == [0]);
}

@("around: windows of a set found before its log was read by another clock are by the clock they were made by")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20]), two: canStore([9, 11])]);
    const before = all(t.evaluation, one);
    t.evaluation.of(one, "x").reclock(LogClock(TimeKind.None, 3600 * second, true));
    const windows = around(t.evaluation, before, lasting(1), lasting(1));
    assert(windows.value.sources[0].clock == t.evaluation.of(one, "x").reading.clock);
    assert(within(t.evaluation, all(t.evaluation, two), windows).value.numbers.empty, "an hour later: no record of two");
}

@("precededBy: the records with a record of another log at most dt before them")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20, 30, noTime]), two: canStore([8, 19, 33])]);
    const x = all(t.evaluation, one), y = all(t.evaluation, two);
    assert(precededBy(t.evaluation, x, y, lasting(2)).value.numbers.array == [0, 1]);
    assert(errorOf(precededBy(t.evaluation, x, y, lasting(-1))).error.kind == CoreErrorKind.badArgument);
}

@("followedBy: the records with a record of another log at most dt after them")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20, 30, noTime]), two: canStore([8, 19, 33])]);
    assert(followedBy(t.evaluation, all(t.evaluation, one), all(t.evaluation, two), lasting(3)).value.numbers.array
        == [2]);
}

@("notPrecededBy: the records with a time and no record of another log at most dt before them")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20, 30, noTime]), two: canStore([8, 19, 33])]);
    assert(notPrecededBy(t.evaluation, all(t.evaluation, one), all(t.evaluation, two), lasting(2)).value.numbers.array
        == [2], "a record of no time is in none");
}

@("notFollowedBy: the records with a time and no record of another log at most dt after them")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20, 30, noTime]), two: canStore([8, 19, 33])]);
    assert(notFollowedBy(t.evaluation, all(t.evaluation, one), all(t.evaluation, two), lasting(3)).value.numbers.array
        == [0, 1]);
}

@("followedBy: a duration to the end of the axis is saturated, not wrapped")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20]), two: canStore([30])]);
    const x = all(t.evaluation, one), y = all(t.evaluation, two);
    assert(followedBy(t.evaluation, x, y, Elapsed(long.max)).value.numbers.array == [0, 1]);
    assert(notFollowedBy(t.evaluation, x, y, Elapsed(long.max)).value.numbers.empty);
}

@("precededBy: within one set, a record is not its own neighbour; one of the same time is")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 10, 20])]);
    const x = all(t.evaluation, one);
    assert(precededBy(t.evaluation, x, x, lasting(0)).value.numbers.array == [0, 1]);
    assert(followedBy(t.evaluation, x, x, lasting(0)).value.numbers.array == [0, 1]);
}

@("notFollowedBy: on a growing log, a window not passed yet is undecided: marked, its records asked apart")
unittest
{
    auto source = new TestSource(canLines([8, 19, 25]));
    auto y = canStore(source);
    source.complete(false); // still written
    auto t = TestEvaluation([one: canStore([10, 20, 30]), two: y]);
    const xs = all(t.evaluation, one), ys = all(t.evaluation, two);
    const yes = followedBy(t.evaluation, xs, ys, lasting(3));
    assert(yes.value.numbers.empty && yes.caveats.undecided);
    const not = notFollowedBy(t.evaluation, xs, ys, lasting(3));
    assert(not.value.numbers.array == [0, 1] && not.caveats.undecided, "30 + 3 is past the last time, 25");
    assert(notFollowedBy(t.evaluation, xs, ys, lasting(3), Verdict.undecided).value.numbers.array == [2]);
    import log_algebra.operations : numbers;

    assert(!notFollowedBy(t.evaluation, numbers(xs, 0, 2), ys, lasting(3)).caveats.undecided,
        "the windows of 10 and 20 passed");

    auto loaded = TestEvaluation([one: canStore([10, 20, 30]), two: canStore([8, 19, 25])]);
    const decided = notFollowedBy(loaded.evaluation, all(loaded.evaluation, one), all(loaded.evaluation, two), lasting(3));
    assert(decided.value.numbers.array == [0, 1, 2] && !decided.caveats.undecided, "a log loaded: decided");
}

@("notFollowedBy: a window that ends at the last time of a growing log is undecided: a record of that time may come")
unittest
{
    import log_algebra.operations : numbers;

    auto source = new TestSource(canLines([8, 19, 23]));
    auto y = canStore(source);
    source.complete(false);
    auto t = TestEvaluation([one: canStore([20]), two: y]);
    const ys = numbers(all(t.evaluation, two), 0, 1); // the record at 23 not one of them
    assert(notFollowedBy(t.evaluation, all(t.evaluation, one), ys, lasting(3), Verdict.undecided).value.numbers.array
        == [0]);
}

@("notFollowedBy: records of the log of y past its snapshot were not judged: undecided")
unittest
{
    import log_algebra.operations : below;

    auto t = TestEvaluation([one: canStore([20]), two: canStore([8, 19, 40])]);
    const ys = below(all(t.evaluation, two), 2); // record 2 not judged
    assert(notFollowedBy(t.evaluation, all(t.evaluation, one), ys, lasting(3), Verdict.undecided).value.numbers.array
        == [0]);
    assert(notFollowedBy(t.evaluation, all(t.evaluation, one), all(t.evaluation, two), lasting(3)).value.numbers.array
        == [0]);
}

@("notPrecededBy: on a growing log out of order, a window without a neighbour is undecided, whatever its last time")
unittest
{
    RecordStore growing(RecordStore store, TestSource source)
    {
        source.complete(false);
        return store;
    }

    auto unordered = new TestSource(canLines([30, 5, 50]));
    auto t = TestEvaluation([one: canStore([20]), two: growing(canStore(unordered), unordered)]);
    const x = all(t.evaluation, one), y = all(t.evaluation, two);
    const not = notPrecededBy(t.evaluation, x, y, lasting(3));
    assert(not.value.numbers.empty && not.caveats.undecided, "a record of time 17 to 20 may still come");
    assert(notPrecededBy(t.evaluation, x, y, lasting(3), Verdict.undecided).value.numbers.array == [0]);
    assert(precededBy(t.evaluation, x, y, lasting(15)).value.numbers.array == [0], "a neighbour found is found");

    auto ordered = new TestSource(canLines([5, 30, 50]));
    auto o = TestEvaluation([one: canStore([20]), two: growing(canStore(ordered), ordered)]);
    assert(notPrecededBy(o.evaluation, all(o.evaluation, one), all(o.evaluation, two), lasting(3)).value.numbers.array
        == [0],
        "in order: the log is past 20");
}

@("notPrecededBy: on a growing log without a time summary, its order unknown: undecided")
unittest
{
    import domain.index.test_store : canStoreUnsummarized;

    auto source = new TestSource(canLines([5, 30, 50]));
    auto y = canStoreUnsummarized(source);
    source.complete(false);
    auto t = TestEvaluation([one: canStore([20]), two: y]);
    const not = notPrecededBy(t.evaluation, all(t.evaluation, one), all(t.evaluation, two), lasting(3));
    assert(not.value.numbers.empty && not.caveats.undecided);
}

@("within: windows that meet at the end of the axis in the log's own time are joined, not refused")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, -10 * second, true); // its own time is 10 s later
    const windows = Caveated!TimeWindows(TimeWindows.of([TimeInterval(long.max - 5, long.max - 4),
        TimeInterval(long.max - 2, long.max)]));
    assert(within(t.evaluation, all(t.evaluation, one), windows).value.numbers.empty, "both at the end of the axis");
}

@("within: a window to the end of the axis takes the records of the log saturated there")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 60, 100])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, long.max - 50 * second, true); // 50 s and later: long.max
    const windows = Caveated!TimeWindows(TimeWindows.of([TimeInterval(long.max, long.max)]));
    assert(within(t.evaluation, all(t.evaluation, one), windows).value.numbers.array == [1, 2]);
}

@("notFollowedBy: y out of order is read whole, not narrowed: the same neighbours")
unittest
{
    double[] times = [31, 11];
    foreach (i; 0 .. 3 * recordsAWindow)
        times ~= 100 + i;
    auto t = TestEvaluation([one: canStore([30, 10, 20]), two: canStore(times)]);
    const x = all(t.evaluation, one), y = all(t.evaluation, two);
    assert(notFollowedBy(t.evaluation, x, y, lasting(2)).value.numbers.array == [2]);
    assert(t.progress.positions >= times.length, "y read whole");
}

@("precededBy: logs of clocks not aligned: marked")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20]), two: canStore([9])]);
    t.logs.clocks[two] = LogClock(TimeKind.SinceBoot);
    const found = precededBy(t.evaluation, all(t.evaluation, one), all(t.evaluation, two), lasting(2));
    assert(found.value.numbers.array == [0] && found.caveats.unaligned == [one, two]);
}

@("notFollowedBy: a few records against a long log read the times of their windows, not of the whole log")
unittest
{
    double[] times;
    foreach (i; 0 .. 40_000)
        times ~= i;
    auto t = TestEvaluation([one: canStore([100, 20_000, 30_000]), two: canStore(times, 4096)]);
    const x = all(t.evaluation, one), y = all(t.evaluation, two);
    assert(followedBy(t.evaluation, x, y, lasting(1)).value.numbers.array == [0, 1, 2]);
    assert(notFollowedBy(t.evaluation, x, y, lasting(1)).value.numbers.empty);
    assert(t.progress.positions < 100, "read only near 100, 20 000 and 30 000");
}

@("followedBy: records of x out of order, y narrowed to their windows: the same neighbours")
unittest
{
    double[] times = [11, 31];
    foreach (i; 0 .. 3 * recordsAWindow)
        times ~= 100 + i; // enough records of y for the windows of x to narrow it
    auto t = TestEvaluation([one: canStore([30, 10, 20]), two: canStore(times)]);
    const x = all(t.evaluation, one), y = all(t.evaluation, two);
    assert(followedBy(t.evaluation, x, y, lasting(2)).value.numbers.array == [0, 1]);
    assert(notFollowedBy(t.evaluation, x, y, lasting(2)).value.numbers.array == [2]);
    assert(precededBy(t.evaluation, x, y, lasting(2)).value.numbers.empty);
}

@("followedBy: y narrowed at the end of the axis keeps its records saturated there")
unittest
{
    double[] times;
    foreach (i; 1 .. recordsAWindow + 1)
        times ~= i * 0.5; // in order before the end of the axis by its clock, and enough for x to narrow y
    times ~= 100; // at the end of the axis, as the record of x
    auto t = TestEvaluation([one: canStore([60]), two: canStore(times)]);
    const late = LogClock(TimeKind.None, long.max - 50 * second, true); // 50 s of its own time and later: long.max
    t.logs.clocks[one] = late;
    t.logs.clocks[two] = late;
    assert(followedBy(t.evaluation, all(t.evaluation, one), all(t.evaluation, two), lasting(0)).value.numbers.array
        == [0]);
}

@("clockOffsets: the differences of the nearest records of two logs in their own times")
unittest
{
    import log_algebra.table : Cell;
    import std.sumtype : match;

    // Events rarer than the offset: else the nearest record is another event's
    auto t = TestEvaluation([one: canStore([10, 20_000, 40_000, 60_000]),
        two: canStore([3610, 23_600, 43_600.5, 63_601])]);
    t.logs.clocks[two] = LogClock(TimeKind.None, 99 * second, true); // not applied
    const table = clockOffsets(t.evaluation, all(t.evaluation, one), all(t.evaluation, two)).value;
    long value(string field) => table.cell(0, table.fieldIndex(field)).match!((long v) => v, _ => long.min);
    assert(table.rowCount == 1);
    assert(value("pairs") == 4);
    assert(value("median") == 3600_250_000_000L, "the mean of the middle two");
    assert(value("min") == 3600 * second && value("max") == 3601 * second);
    assert(value("q1") == 3600 * second && value("q3") == 3600_750_000_000L);
}

@("offsetTo: the nearer neighbour of a time and the difference to it, saturated at the ends of long, not wrapped")
unittest
{
    import log_algebra.time_join : Nearest;

    long d;
    assert(offsetTo(10, Nearest(true, 7, true, 12), d) && d == 2, "the nearer one");
    assert(offsetTo(10, Nearest(true, 8, true, 12), d) && d == -2, "a tie: the one before");
    assert(offsetTo(10, Nearest(false, 0, true, 15), d) && d == 5);
    assert(!offsetTo(10, Nearest.init, d), "no neighbour");
    assert(offsetTo(long.min + 1, Nearest(true, long.min + 1, true, long.max), d) && d == 0,
        "the one before, far nearer: a distance of the one after wrapped would make it nearer");
    assert(offsetTo(long.min + 1, Nearest(false, 0, true, long.max), d) && d == long.max, "saturated");
}

@("clockOffsets: the caveats of its operands, none of its own though it relates logs of clocks not aligned")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20]), two: canStore([3610, 3620])]);
    t.logs.clocks[two] = LogClock(TimeKind.Local);
    auto a = all(t.evaluation, one);
    assert(clockOffsets(t.evaluation, a, all(t.evaluation, two)).caveats.empty, "it is what aligns them");
    a.caveats = Caveats([DocumentId(3)], true);
    assert(clockOffsets(t.evaluation, a, all(t.evaluation, two)).caveats == a.caveats);

    auto counted = TestEvaluation([one: canStore([10, 20]), two: canStore([3610, 3620])]);
    counted.logs.clocks[two] = LogClock(TimeKind.LocalNoDate);
    assert(clockOffsets(counted.evaluation, all(counted.evaluation, one), all(counted.evaluation, two)).caveats
        == Caveats(datesCounted: true),
        "the days of a log are counted");
}

@("range, around, within: the caveats of their operands go on")
unittest
{
    auto t = TestEvaluation([one: canStore([10, 20]), two: canStore([11, 21])]);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats([DocumentId(3)], true);
    assert(range(t.evaluation, a, at(0), at(100)).caveats == a.caveats);
    const windows = around(t.evaluation, a, lasting(1), lasting(1));
    assert(windows.caveats == a.caveats);
    auto b = all(t.evaluation, two);
    b.caveats = Caveats(null, true);
    assert(within(t.evaluation, b, windows).caveats == Caveats([DocumentId(3)], true));
}

@("range, within, around, the neighbours, clockOffsets: a set made before the head of its log went is marked")
unittest
{
    import domain.index.test_store : ringStore;
    import formats.can.candump : CandumpFormat;

    auto store = ringStore(canLines([1, 2, 3, 4, 5]), new CandumpFormat());
    Caveated!ComputedRecords old;
    {
        auto early = TestEvaluation([one: store]);
        old = all(early.evaluation, one);
    }
    store.trim(store.records.offsetOf(2));
    auto t = TestEvaluation([one: store, two: canStore([2, 4])]);
    const other = all(t.evaluation, two);
    static immutable log = [DocumentId(1)];

    const inRange = range(t.evaluation, old, at(1), at(5));
    assert(inRange.value.numbers.array == [2, 3] && inRange.caveats.trimmed == log);
    assert(within(t.evaluation, old, window(at(1), at(5))).caveats.trimmed == log);
    const windows = around(t.evaluation, old, lasting(0), lasting(0.5));
    assert(windows.value.intervals.length == 3 && windows.caveats.trimmed == log);
    // The record of second 2 has no neighbour any more: the one it had is gone, the answer marked
    const preceded = precededBy(t.evaluation, other, old, lasting(0.5));
    assert(preceded.value.numbers.array == [1] && preceded.caveats.trimmed == log);
    const followed = followedBy(t.evaluation, old, other, lasting(1));
    assert(followed.value.numbers.array == [2, 3] && followed.value.reading.first == 2);
    assert(followed.caveats.trimmed == log);
    assert(clockOffsets(t.evaluation, old, other).caveats.trimmed == log);
    assert(clockOffsets(t.evaluation, other, old).caveats.trimmed == log);
}
