//! The values of the record sets, computed: a record set, a set of spans, windows of time, a
//! table, a scalar (no value, a number, a time, a duration, a record), with their caveats
//! (Value: one wrapper outside, the caveats read alike whatever the value). An operation gives
//! its own exact type (Caveated!Number where there is always an answer, Caveated!(Nullable!Moment)
//! where the question may make no sense for the data); toValue makes a Value of it, for the
//! binding: a Nullable without a value is the scalar NoValue (null of a script).
module log_algebra.value;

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
