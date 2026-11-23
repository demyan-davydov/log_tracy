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
    LogReading reading;
    RecordNumbers numbers;

    //! @returns every record of the log of `reading` below `end`, as one run, of a reading no
    //!   longer than that (not a set cut: that is operations.below)
    static ComputedRecords allBelow(in LogReading reading, size_t end) pure nothrow
    {
        import log_algebra.numbers : Run;

        LogReading cut = reading;
        if (end < cut.snapshot)
            cut.snapshot = end;
        const runs = cut.snapshot == 0 ? null : [Run(0, cast(uint)(cut.snapshot - 1))];
        return ComputedRecords(cut, RecordNumbers.ofRuns(runs));
    }
}
