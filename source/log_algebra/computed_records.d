//! A record set computed: the numbers of some records of one log, and the reading of the log
//! they were found in (its generation and how many records it had then: a set of another
//! generation is of a log read anew, its numbers no longer hold). Its caveats go beside it
//! (log_algebra/caveats.Caveated).
module log_algebra.computed_records;

import log_algebra.log_ref : LogReading;
import log_algebra.numbers : RecordNumbers;

//! Records of one log, computed
struct ComputedRecords
{
    LogReading reading; //!< of its log, without a clock: the times of its records are read by the log's now
    RecordNumbers numbers;

    //! @param reading - of its log: its clock is not kept (LogClock.init): the numbers hold by any
    //!   clock its log is read by, and whatever reads a time reads it by the log's clock now
    this(in LogReading reading, RecordNumbers numbers = RecordNumbers.init) pure nothrow @nogc
    {
        import log_algebra.clock : LogClock;

        this.reading = reading;
        this.reading.clock = LogClock.init;
        this.numbers = numbers;
    }

    //! @returns every record the log has by `reading` below `end`, as one run, of a reading no
    //!   longer than that (not a set cut: that is operations.below)
    static ComputedRecords allBelow(in LogReading reading, size_t end) pure nothrow
    {
        import log_algebra.numbers : Run;

        LogReading cut = reading;
        if (end < cut.snapshot)
            cut.snapshot = end;
        const runs = cut.snapshot <= cut.first ? null
            : [Run(cast(uint) cut.first, cast(uint)(cut.snapshot - 1))];
        return ComputedRecords(cut, RecordNumbers.ofRuns(runs));
    }

    //! @returns the bytes of memory the set holds: its numbers, and itself
    size_t bytes() const pure nothrow @nogc
    {
        return ComputedRecords.sizeof + numbers.bytes;
    }

    //! @returns the set in memory of its own: the numbers of a cut of a bigger set are not a slice
    //!   of its array (RecordNumbers.compacted)
    ComputedRecords compacted() const pure nothrow
    {
        return ComputedRecords(reading, numbers.compacted);
    }
}

//! @returns the numbers of `numbers` the log has by `reading`: from its first record left to its
//!   snapshot
RecordNumbers heldBy(const RecordNumbers numbers, in LogReading reading) pure nothrow
{
    return numbers.cut(reading.first, reading.snapshot);
}

@("ComputedRecords: a set keeps no clock: its numbers hold by any clock its log is read by")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.clock : LogClock;
    import log_algebra.log_ref : LogRef;

    const reading = LogReading(LogRef(DocumentId(1), 1), 10, LogClock.zoned(60));
    assert(ComputedRecords(reading, RecordNumbers.init).reading.clock == LogClock.init);
    assert(ComputedRecords.allBelow(reading, 5).reading.clock == LogClock.init);
    assert(ComputedRecords(reading, RecordNumbers.init).reading.snapshot == 10, "the rest of the reading kept");
}

@("ComputedRecords.allBelow: from the first record left; none if the end or the snapshot is before it")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;

    LogReading reading = LogReading(LogRef(DocumentId(1), 1), 10);
    reading.first = 6;
    assert(ComputedRecords.allBelow(reading, 99).numbers.array == [6, 7, 8, 9]);
    assert(ComputedRecords.allBelow(reading, 8).numbers.array == [6, 7]);
    assert(ComputedRecords.allBelow(reading, 6).numbers.empty && ComputedRecords.allBelow(reading, 3).numbers.empty);
    reading.first = 10;
    assert(ComputedRecords.allBelow(reading, 99).numbers.empty, "no record left");
}

@("heldBy: the numbers from the first record left to the snapshot, of either form")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;
    import log_algebra.numbers : Run;

    LogReading reading = LogReading(LogRef(DocumentId(1), 1), 10);
    reading.first = 4;
    assert(heldBy(RecordNumbers.of([1, 4, 9, 10]), reading).array == [4, 9]);
    assert(heldBy(RecordNumbers.ofRuns([Run(0, 5), Run(8, 20)]), reading).array == [4, 5, 8, 9]);
    reading.first = 12;
    assert(heldBy(RecordNumbers.of([1, 4, 9, 13]), reading).empty);
}

@("ComputedRecords.allBelow: every record below an end, of a reading cut to it; none of an empty log")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;

    const reading = LogReading(LogRef(DocumentId(1), 1), 10);
    const some = ComputedRecords.allBelow(reading, 4);
    assert(some.reading.snapshot == 4 && some.numbers.array == [0, 1, 2, 3], "an end inside the snapshot cuts it");
    const every = ComputedRecords.allBelow(reading, 99);
    assert(every.reading.snapshot == 10 && every.numbers.length == 10, "an end past it: the snapshot holds");
    const none = ComputedRecords.allBelow(reading, 0);
    assert(none.numbers.empty && none.reading.snapshot == 0);
    LogReading empty = reading;
    empty.snapshot = 0;
    assert(ComputedRecords.allBelow(empty, 5).numbers.empty, "an empty log");
}

@("ComputedRecords.bytes: its numbers and itself, whichever form the numbers are in")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;
    import log_algebra.numbers : Run;

    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    const written = ComputedRecords(reading, RecordNumbers.of([3, 5, 9]));
    assert(written.bytes == ComputedRecords.sizeof + 3 * uint.sizeof);
    const runs = ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, 99)]));
    assert(runs.bytes == ComputedRecords.sizeof + runs.numbers.bytes && runs.numbers.bytes < 100);
    assert(ComputedRecords.init.bytes == ComputedRecords.sizeof);
}

@("ComputedRecords.compacted: the same set, its numbers not a slice of the array of a bigger one")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;

    const reading = LogReading(LogRef(DocumentId(1), 1), 100);
    const big = ComputedRecords(reading, RecordNumbers.of([1, 2, 3, 4, 5, 6, 7, 8]));
    const slice = ComputedRecords(reading, big.numbers.cut(2, 5));
    const own = slice.compacted;
    assert(own.reading == reading && own.numbers.array == [2, 3, 4]);
    assert(own.numbers.array.ptr !is slice.numbers.array.ptr);
}
