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

//! A time on the common axis, nanoseconds
struct Moment
{
    long ns;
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
alias Scalar = SumType!(NoValue, Number, Moment, Elapsed, RecordRef);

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
//! @throws CoreException (internalFault) for a kind that can't be kept yet: only record sets
//!   and numbers can, the others come with the operations that give them
size_t bytesOf(const Value value)
{
    import std.sumtype : match;

    return value.value.match!((const ComputedRecords set) => set.bytes, (const Scalar s) => s.match!(
        (const Number _) => Value.sizeof, (_) => cannotKeep!size_t), (_) => cannotKeep!size_t);
}

//! @returns the logs `value` is of, in order: its numbers hold for those readings only
//! @throws CoreException (internalFault) as bytesOf
immutable(DocumentId)[] logsOf(const Value value)
{
    import std.sumtype : match;

    return value.value.match!((const ComputedRecords set) => [set.reading.log.log].idup,
        (const Scalar s) => s.match!((const Number _) => (immutable(DocumentId)[]).init,
            (_) => cannotKeep!(immutable(DocumentId)[])), (_) => cannotKeep!(immutable(DocumentId)[]));
}

//! @returns `value` in memory of its own, to be kept: a cut of a bigger set is no slice of its array
Value compacted(const Value value)
{
    import std.sumtype : match;

    return value.value.match!((const ComputedRecords set) => Value(Datum(set.compacted), value.caveats),
        (const Scalar s) => s.match!((const Number _) {
            Value copy = value;
            return copy;
        }, (_) => cannotKeep!Value), (_) => cannotKeep!Value);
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

@("bytesOf: the cut of a set, not the whole; a number a value; the other kinds not")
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
    assert(bytesOf(Value(Datum(Scalar(Number(7))))) == Value.sizeof);
    foreach (refused; [Value(Datum(Table.init)), Value(Datum(Scalar(Moment(5)))),
        Value(Datum(Scalar(RecordRef(LogRef(DocumentId(1), 2), 4))))])
    {
        auto e = collectException!CoreException(bytesOf(refused));
        assert(e !is null && e.error.kind == CoreErrorKind.internal && e.error.where == "keep");
    }
}

@("logsOf: the log of a set, none for a number, a fault for the other kinds")
unittest
{
    import log_algebra.core_error : CoreException;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;
    import std.exception : collectException;

    const reading = LogReading(LogRef(DocumentId(3), 2), 100);
    const set = Value(Datum(ComputedRecords(reading, RecordNumbers.of([1, 2]))));
    assert(logsOf(set) == [DocumentId(3)]);
    assert(logsOf(Value(Datum(Scalar(Number(7))))).length == 0);
    assert(collectException!CoreException(logsOf(Value(Datum(Table.init)))) !is null);
    assert(collectException!CoreException(logsOf(Value(Datum(Scalar(Moment(5)))))) !is null);
}

@("compacted: a set with numbers of its own, its caveats kept; a number as it is")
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
    const number = Value(Datum(Scalar(Number(7))), caveats);
    assert(compacted(number) == number);
}
