//! What a value of the record sets carries besides itself (Caveats): the logs it related by
//! clocks not aligned (log_algebra/clock), and whether an operation over a growing log left
//! records undecided in it. They are about how an answer was found, so an empty value and no
//! value have them too. A value and its caveats go together (Caveated): an operation takes its
//! operands so and joins their caveats into its result; a flag, not a count, so that a value
//! joined with itself or cut keeps a true caveat (which records and how many: the operation
//! again, asked for the undecided ones). The log sources (log_algebra/log_source) see values
//! without them.
module log_algebra.caveats;

import domain.document_id : DocumentId;
import log_algebra.log_ref : LogReading;

//! @brief The caveats of a value: none (Caveats.init) mostly
struct Caveats
{
    immutable(DocumentId)[] unaligned; //!< logs related by their time while their clocks are not aligned, in order
    bool undecided; //!< an operation the value was made of left records undecided (a growing log)

    //! @returns true if there are none
    bool empty() const pure nothrow @nogc
    {
        return unaligned.length == 0 && !undecided;
    }

    //! @returns the caveats of both
    Caveats join(const Caveats other) const pure nothrow
    {
        if (other.unaligned.length == 0)
            return Caveats(unaligned, undecided || other.undecided);
        if (unaligned.length == 0)
            return Caveats(other.unaligned, undecided || other.undecided);
        immutable(DocumentId)[] logs;
        size_t i, j;
        while (i < unaligned.length || j < other.unaligned.length)
        {
            const fromThis = j == other.unaligned.length
                || (i < unaligned.length && unaligned[i].toInt <= other.unaligned[j].toInt);
            const log = fromThis ? unaligned[i] : other.unaligned[j];
            if (fromThis)
                ++i;
            else
                ++j;
            if (logs.length == 0 || logs[$ - 1] != log)
                logs ~= log;
        }
        return Caveats(logs, undecided || other.undecided);
    }

    //! @returns the caveat of relating the logs of `a` and `b` by time: theirs if their clocks
    //!   are not aligned (log_algebra/clock.aligned), else none
    static Caveats relating(const LogReading a, const LogReading b) pure nothrow
    {
        import log_algebra.clock : aligned;

        if (aligned(a.log, a.clock, b.log, b.clock))
            return Caveats.init;
        const first = a.log.log.toInt <= b.log.log.toInt ? a.log.log : b.log.log;
        const second = first == a.log.log ? b.log.log : a.log.log;
        return Caveats([first, second]);
    }
}

//! @brief A value of the record sets with its caveats: what an operation takes and gives
struct Caveated(T)
{
    T value;
    Caveats caveats; //!< none mostly
}

@("Caveats.join: the logs of both, once each and in order; undecided if either is")
unittest
{
    const a = Caveats([DocumentId(1), DocumentId(3)], true), b = Caveats([DocumentId(2), DocumentId(3)]);
    const both = a.join(b);
    assert(both.unaligned == [DocumentId(1), DocumentId(2), DocumentId(3)] && both.undecided);
    assert(a.join(a) == a, "a value joined with itself: the same caveats");
    assert(!b.join(b).undecided);
    assert(Caveats.init.empty && !a.empty && !Caveats(null, true).empty);
    assert(a.join(Caveats.init) == a);
}

@("Caveats.relating: the logs of two readings if their clocks are not aligned")
unittest
{
    import log_algebra.clock : LogClock;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_core.log_message : TimeKind;

    const utc1 = LogReading(LogRef(DocumentId(1), 1), 10, LogClock(TimeKind.Absolute));
    const utc2 = LogReading(LogRef(DocumentId(2), 1), 10, LogClock(TimeKind.Absolute));
    const local = LogReading(LogRef(DocumentId(3), 1), 10, LogClock(TimeKind.Local));
    assert(Caveats.relating(utc1, utc2).empty);
    assert(Caveats.relating(local, utc1).unaligned == [DocumentId(1), DocumentId(3)]);
    assert(Caveats.relating(local, local).empty, "one log");
}
