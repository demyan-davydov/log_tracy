//! A record set computed: the numbers of some records of one log, and the reading of the log
//! they were found in (its generation and how many records it had then: a set of another
//! generation is of a log read anew, its numbers no longer hold), and its caveats.
module log_algebra.computed_records;

import log_algebra.caveats : Caveats;
import log_algebra.log_ref : LogReading;
import log_algebra.numbers : RecordNumbers;

//! Records of one log, computed
struct ComputedRecords
{
    LogReading reading;
    RecordNumbers numbers;
    Caveats caveats; //!< none mostly
}
