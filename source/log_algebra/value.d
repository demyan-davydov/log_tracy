//! The values of the record sets, computed: a record set, a set of spans, windows of time, a
//! table, a scalar (a number, a time, a duration, a record). What an expression gives when it is evaluated.
module log_algebra.value;

import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogRef;
import log_algebra.spans : SpanSet;
import log_algebra.table : Table;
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

//! A scalar value
alias Scalar = SumType!(Number, Moment, Elapsed, RecordRef);

//! A computed value
alias Value = SumType!(ComputedRecords, SpanSet, TimeWindows, Table, Scalar);

// A guard of the shape of Value, not of logic of its own: it couldn't fail before the code
@("Value: holds each kind and gives it back")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.log_ref : LogReading;
    import std.sumtype : match;

    const records = Value(ComputedRecords(LogReading(LogRef(DocumentId(1), 2), 10), RecordNumbers.of([3, 1])));
    assert(records.match!((const ComputedRecords r) => r.numbers.array == [1, 3] && r.reading.snapshot == 10, _ => false));
    const record = Value(Scalar(RecordRef(LogRef(DocumentId(1), 2), 7)));
    assert(record.match!((const Scalar s) => s.match!((const RecordRef r) => r.record == 7, _ => false), _ => false));
    const time = Value(Scalar(Moment(5)));
    assert(time.match!((const Scalar s) => s.match!((Moment m) => m.ns == 5, _ => false), _ => false));
    assert(Value(SpanSet.init).match!((const SpanSet _) => true, _ => false));
    assert(Value(TimeWindows.init).match!((const TimeWindows _) => true, _ => false));
    assert(Value(Table.init).match!((const Table _) => true, _ => false));
}
