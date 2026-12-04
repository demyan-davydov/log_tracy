//! The values of the record sets, computed: a record set, a set of spans, windows of time, a
//! table, a scalar (no value, a number, a time, a duration, a record), with their caveats
//! (Value: one wrapper outside, the caveats read alike whatever the value). An operation gives
//! its own exact type (Caveated!Number where there is always an answer, Caveated!(Nullable!Moment)
//! where the question may make no sense for the data); toValue makes a Value of it, for the
//! binding: a Nullable without a value is the scalar NoValue (null of a script).
module log_algebra.value;

import domain.document_id : DocumentId;
import log_algebra.caveats : Caveated;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogRef;
import log_algebra.spans : SpanSet;
import log_algebra.table : NoValue, Table;
import log_algebra.time_windows : TimeWindows;
import std.sumtype : SumType;

//! A number: a count, a position
struct Number
{
    long value;
}

//! A number with a fraction: what a program computed (a length in milliseconds, a ratio)
struct Real
{
    double value;
}

//! A time on the common axis, nanoseconds
struct Moment
{
    long ns;
}

//! @returns `ns` nanoseconds in milliseconds with the fraction, as exact as a double holds it:
//!   a time or a length as a script and an answer count it
double milliseconds(long ns) pure nothrow @nogc @safe
{
    return cast(double)(ns / 1_000_000) + cast(double)(ns % 1_000_000) / 1e6;
}

//! A duration, nanoseconds
struct Elapsed
{
    long ns;
}

//! One record: its log and its number
struct RecordRef
{
    LogRef log;
    uint record;
}

//! A scalar value: NoValue where a question has no answer for the data (the first time of a
//! set without one), as NULL of SQL is a value of any scalar type
alias Scalar = SumType!(NoValue, Number, Real, Moment, Elapsed, RecordRef);

//! A computed value, without its caveats
alias Datum = SumType!(ComputedRecords, SpanSet, TimeWindows, Table, Scalar);

//! A computed value with its caveats
alias Value = Caveated!Datum;

//! @returns the value of what an operation gave, its caveats kept
Value toValue(T)(const Caveated!T given)
{
    return Value(datumOf(given.value), given.caveats);
}

//! @returns the bytes of memory `value` holds: what a place that keeps values counts them by
//! @throws CoreException (internalFault) for a kind that can't be kept yet: windows (two numbers
//!   make them again) and a table with a field of spans (no operation gives one)
size_t bytesOf(const Value value)
{
    import log_algebra.log_ref : LogReading;
    import log_algebra.spans : Span;
    import std.sumtype : match;

    return value.value.match!((const ComputedRecords set) => set.bytes, (const Scalar _) => Value.sizeof,
        (const Table table) => Value.sizeof + keptTable(table).bytes,
        (const SpanSet s) => Value.sizeof + s.spans.length * Span.sizeof + s.readings.length * LogReading.sizeof,
        (_) => cannotKeep!size_t);
}

//! @returns the logs `value` is of, each with the reading of it (generation) its numbers hold
//!   for, each once: none for a value of its own (a scalar but a record, a table of no sets)
//! @throws CoreException (internalFault) as bytesOf
immutable(LogRef)[] logsOf(const Value value)
{
    import std.sumtype : match;

    return value.value.match!((const ComputedRecords set) => [set.reading.log].idup,
        (const Scalar s) => s.match!((const RecordRef r) => [r.log].idup, (_) => (immutable(LogRef)[]).init),
        (const Table table) => logsOfCells(keptTable(table)), (const SpanSet s) => logsOfSpans(s),
        (_) => cannotKeep!(immutable(LogRef)[]));
}

//! @returns `value` in memory of its own, to be kept: a cut of a bigger set is no slice of its
//!   array, nor a set of a cell of a table, nor spans a slice of more; a scalar and a table of
//!   values are (a table shares only its immutable rows)
//! @throws CoreException (internalFault) as bytesOf
Value compacted(const Value value)
{
    import log_algebra.table : withSets;
    import std.sumtype : match;

    Value copy = value;
    return value.value.match!((const ComputedRecords set) => Value(Datum(set.compacted), value.caveats),
        (const Scalar _) => copy, (const Table table) => Value(Datum(withSets(keptTable(table),
        (ref const ComputedRecords set) => set.compacted)), value.caveats),
        (const SpanSet s) => Value(Datum(s.withSpans(s.spans)), value.caveats), (_) => cannotKeep!Value);
}

// The logs of the readings of `spans`, each once (of no spans too: the log they were found in)
private immutable(LogRef)[] logsOfSpans(const SpanSet spans)
{
    immutable(LogRef)[] logs;
    foreach (ref reading; spans.readings)
        logs ~= reading.log;
    return logs;
}

// The logs of the sets of the cells of `table`, each once, in the order of their first cells
private immutable(LogRef)[] logsOfCells(const Table table)
{
    import log_algebra.table : eachSet;
    import std.algorithm.searching : canFind;

    immutable(LogRef)[] logs;
    eachSet(table, (ref const ComputedRecords set) {
        if (!logs.canFind(set.reading.log))
            logs ~= set.reading.log;
    });
    return logs;
}

// `table`, if it can be kept: no field of spans
private const(Table) keptTable(const Table table)
{
    import log_algebra.table : CellType;

    foreach (ref field; table.fields)
        if (field.type == CellType.spans)
            return cannotKeep!(const Table);
    return table;
}

private T cannotKeep(T)()
{
    import log_algebra.core_error : internalFault;

    throw internalFault("keep", "a value of this kind can't be kept yet");
}

// The datum of `value`: a scalar kind as a Scalar, a Nullable without a value as NoValue
private Datum datumOf(T)(const T value)
{
    import std.meta : staticIndexOf;
    import std.traits : isInstanceOf, Unqual;
    import std.typecons : Nullable;

    alias U = Unqual!T;
    static if (isInstanceOf!(Nullable, U))
        return value.isNull ? Datum(Scalar(NoValue())) : datumOf(value.get);
    else static if (staticIndexOf!(U, Scalar.Types) >= 0)
    {
        U copy = value; // values share only what is immutable: a copy is not const
        return Datum(Scalar(copy));
    }
    else static if (staticIndexOf!(U, Datum.Types) >= 0)
    {
        U copy = value;
        return Datum(copy);
    }
    else
        static assert(false, U.stringof ~ " is no value of the record sets");
}

@("toValue: a value of each kind with its caveats; a Nullable without a value is the scalar NoValue")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.caveats : Caveats;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import std.sumtype : match;
    import std.typecons : Nullable, nullable;

    const undecided = Caveats(null, true);
    const records = toValue(Caveated!ComputedRecords(ComputedRecords(LogReading(LogRef(DocumentId(1), 2), 10),
        RecordNumbers.of([3, 1])), undecided));
    assert(records.caveats == undecided);
    assert(records.value.match!((const ComputedRecords r) => r.numbers.array == [1, 3], _ => false));
    assert(toValue(Caveated!SpanSet(SpanSet.init)).value.match!((const SpanSet _) => true, _ => false));
    assert(toValue(Caveated!TimeWindows(TimeWindows.init)).value.match!((const TimeWindows _) => true, _ => false));
    assert(toValue(Caveated!Table(Table.init)).value.match!((const Table _) => true, _ => false));

    bool scalarIs(alias pred)(const Value v)
    {
        return v.value.match!((const Scalar s) => s.match!(pred, _ => false), _ => false);
    }

    assert(scalarIs!((Number n) => n.value == 7)(toValue(Caveated!Number(Number(7)))));
    assert(scalarIs!((const RecordRef r) => r.record == 4)(toValue(Caveated!RecordRef(RecordRef(LogRef(DocumentId(1),
        2), 4)))));
    assert(scalarIs!((Moment m) => m.ns == 5)(toValue(Caveated!(Nullable!Moment)(nullable(Moment(5))))));
    const none = toValue(Caveated!(Nullable!Moment)(Nullable!Moment.init, undecided));
    assert(scalarIs!((NoValue _) => true)(none), "no value");
    assert(none.caveats == undecided, "no value has caveats too: none yet, on a growing log");
    static assert(!__traits(compiles, toValue(Caveated!int(1))), "no value of the record sets");
}

@("bytesOf: the cut of a set, not the whole; a scalar a value; a table its cells, the numbers of its sets; a table of spans not")
unittest
{
    import log_algebra.caveats : Caveats;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import std.exception : collectException;

    const reading = LogReading(LogRef(DocumentId(3), 2), 100);
    const big = ComputedRecords(reading, RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]));
    const set = Value(Datum(ComputedRecords(reading, big.numbers.cut(2, 5))), Caveats(null, true));
    assert(bytesOf(set) == ComputedRecords.sizeof + 3 * uint.sizeof, "the cut, not the whole");
    foreach (scalar; [Scalar(Number(7)), Scalar(Real(2.5)), Scalar(Moment(5)), Scalar(Elapsed(5)),
            Scalar(RecordRef(LogRef(DocumentId(1), 2), 4))])
        assert(bytesOf(Value(Datum(scalar))) == Value.sizeof);
    const table = testTable();
    assert(bytesOf(Value(Datum(table))) == Value.sizeof + table.bytes);
    const sets = tableOfSets();
    assert(bytesOf(Value(Datum(sets))) == Value.sizeof + sets.bytes && sets.bytes > 3 * uint.sizeof);
    auto e = collectException!CoreException(bytesOf(Value(Datum(tableOfSpans()))));
    assert(e !is null && e.error.kind == CoreErrorKind.internal && e.error.where == "keep");
}

@("logsOf: the reading of a log of a set or a record, of the sets of a table each once; none for a value of its own")
unittest
{
    import log_algebra.core_error : CoreException;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import std.exception : collectException;

    const log = LogRef(DocumentId(3), 2);
    const set = Value(Datum(ComputedRecords(LogReading(log, 100), RecordNumbers.of([1, 2]))));
    assert(logsOf(set) == [log]);
    assert(logsOf(Value(Datum(Scalar(RecordRef(log, 4))))) == [log]);
    foreach (own; [Scalar(Number(7)), Scalar(Real(2.5)), Scalar(Moment(5)), Scalar(Elapsed(5))])
        assert(logsOf(Value(Datum(own))).length == 0);
    assert(logsOf(Value(Datum(testTable()))).length == 0, "a table of values is of no log");
    assert(logsOf(Value(Datum(tableOfSets()))) == [setsLog], "the log of its sets, once");
    assert(collectException!CoreException(logsOf(Value(Datum(tableOfSpans())))) !is null);
}

version (unittest)
{
    // Spans of log 3: three, and the first two of them picked (a slice of the array of all)
    private struct TestSpans
    {
        SpanSet all, some;
    }

    private TestSpans testSpans()
    {
        import log_algebra.key : Key;
        import log_algebra.log_ref : LogReading;
        import log_algebra.spans : Span;
        import utils.interval_set : Interval;

        const all = SpanSet.of([Span(DocumentId(3), Interval(0, 4)), Span(DocumentId(3), Interval(6, 9)),
            Span(DocumentId(3), Interval(12, 12))], [LogReading(LogRef(DocumentId(3), 2), 100)], Key.none);
        return TestSpans(all, all.withSpans(all.spans[0 .. 2]));
    }
}

@("bytesOf: spans by their array and the readings of their logs")
unittest
{
    import log_algebra.log_ref : LogReading;
    import log_algebra.spans : Span;

    assert(bytesOf(Value(Datum(testSpans.some))) == Value.sizeof + 2 * Span.sizeof + LogReading.sizeof);
}

@("logsOf: spans of the logs of their readings, of no spans too")
unittest
{
    import log_algebra.key : Key;
    import log_algebra.log_ref : LogReading;

    const log = LogRef(DocumentId(3), 2);
    assert(logsOf(Value(Datum(testSpans.some))) == [log]);
    assert(logsOf(Value(Datum(SpanSet.of(null, [LogReading(log, 100)], Key.none)))) == [log], "no spans: their log");
}

@("compacted: spans in an array of their own, their readings and caveats kept")
unittest
{
    import log_algebra.caveats : Caveats;
    import std.sumtype : match;

    const spans = testSpans;
    const caveats = Caveats(null, true);
    const value = Value(Datum(spans.some), caveats);
    const own = compacted(value);
    assert(own.caveats == caveats && bytesOf(own) == bytesOf(value));
    assert(own.value.match!((const SpanSet s) => s.spans == spans.some.spans && s.spans.ptr !is spans.all.spans.ptr
        && s.readings == spans.some.readings, _ => false));
}

@("compacted: a set with numbers of its own, its caveats kept; a scalar and a table of values as they are")
unittest
{
    import log_algebra.caveats : Caveats;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import std.sumtype : match;

    const reading = LogReading(LogRef(DocumentId(3), 2), 100);
    const caveats = Caveats(null, true);
    const big = ComputedRecords(reading, RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]));
    const set = Value(Datum(ComputedRecords(reading, big.numbers.cut(2, 5))), caveats);
    const own = compacted(set);
    assert(own.caveats == caveats);
    assert(own.value.match!((const ComputedRecords r) => r.numbers.array == [2, 3, 4]
        && r.numbers.array.ptr !is big.numbers.cut(2, 5).array.ptr, _ => false));
    foreach (scalar; [Scalar(Number(7)), Scalar(Real(2.5)), Scalar(Moment(5)), Scalar(Elapsed(5)),
            Scalar(RecordRef(reading.log, 4))])
        assert(compacted(Value(Datum(scalar), caveats)) == Value(Datum(scalar), caveats));
    const table = Value(Datum(testTable()), caveats);
    assert(compacted(table) == table);
}

@("bytesOf: of a value the same before and after compacted: room can be judged before the copy")
unittest
{
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;

    const reading = LogReading(setsLog, 100);
    const big = RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]);
    const set = Value(Datum(ComputedRecords(reading, big.cut(2, 5))));
    assert(bytesOf(set) == bytesOf(compacted(set)));
    auto builder = TableBuilder([Field("key", CellType.text), Field("records", CellType.records)]);
    builder.addRow([Cell("a"), Cell(ComputedRecords(reading, big.cut(2, 5)))]);
    builder.addRow([Cell("b"), Cell(ComputedRecords(reading, big.cut(6, 8)))]);
    const table = Value(Datum(builder.build()));
    assert(bytesOf(table) == bytesOf(compacted(table)));
}

@("compacted: a table of sets with sets of numbers of their own, its other cells and caveats kept")
unittest
{
    import log_algebra.caveats : Caveats;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import std.sumtype : match;

    const reading = LogReading(setsLog, 100);
    const big = RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]);
    auto builder = TableBuilder([Field("key", CellType.text), Field("records", CellType.records)]);
    builder.addRow([Cell("a"), Cell(ComputedRecords(reading, big.cut(2, 5)))]);
    const caveats = Caveats(null, true);
    const own = compacted(Value(Datum(builder.build()), caveats));
    assert(own.caveats == caveats);
    assert(own.value.match!((const Table t) => t.cell(0, 0).match!((string k) => k == "a", _ => false)
        && t.cell(0, 1).match!((const ComputedRecords r) => r.numbers.array == [2, 3, 4]
        && r.numbers.array.ptr !is big.cut(2, 5).array.ptr && r.reading == reading, _ => false), _ => false));
}

version (unittest)
{
    import log_algebra.table : Cell, CellType, Field, TableBuilder;

    // A table of values: a record, a time, a text
    private Table testTable()
    {
        auto builder = TableBuilder([Field("record", CellType.integer), Field("col.time", CellType.time),
            Field("col.payload", CellType.text)]);
        builder.addRow([Cell(1L), Cell(5L), Cell("connected")]);
        builder.addRow([Cell(2L), Cell(NoValue()), Cell("retry")]);
        return builder.build();
    }

    // The log of the sets of tableOfSets
    private enum setsLog = LogRef(DocumentId(5), 3);

    // A table with a field of sets of one log, two rows
    private Table tableOfSets()
    {
        import log_algebra.log_ref : LogReading;
        import log_algebra.numbers : RecordNumbers;

        auto builder = TableBuilder([Field("key", CellType.text), Field("records", CellType.records)]);
        builder.addRow([Cell("a"), Cell(ComputedRecords(LogReading(setsLog, 100), RecordNumbers.of([1, 4])))]);
        builder.addRow([Cell("b"), Cell(ComputedRecords(LogReading(setsLog, 100), RecordNumbers.of([2])))]);
        return builder.build();
    }

    // A table with a field of spans
    private Table tableOfSpans()
    {
        auto builder = TableBuilder([Field("key", CellType.text), Field("spans", CellType.spans)]);
        builder.addRow([Cell("a"), Cell(SpanSet.init)]);
        return builder.build();
    }
}
