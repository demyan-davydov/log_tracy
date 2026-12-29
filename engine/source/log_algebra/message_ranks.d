//! The rankings of the messages of record sets a host keeps between the pages of topMessages (MessageRankings): of each
//! template of the texts of a set, apart for each sender, its count, its first record and the bytes of its key
//! (RankedMessage), in the
//! order of the rank, so that a page past the first is read without counting the set again. A ranking is of one set
//! (its reading but its clock: log_ref.sameRecords, and the digest of its numbers: RecordNumbers.digest, which
//! holds none of them), of the texts it was counted by (LogSource.textsOf: descriptions taken since give others, and the
//! last record of the set may have got more), of the
//! columns of its sender and of its order (the least first or not). Its weight is 12 bytes
//! a message (RankedMessage: a count, a first record, the bytes of its key); past the budget of the rankings the one
//! asked for longest ago goes first.
module log_algebra.message_ranks;

import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading, sameRecords;
import log_algebra.log_source : TextsRead;
import log_algebra.numbers : NumbersDigest;

//! A message of a ranking: how many records it has, the first of them by number in its log, and the bytes of its key
//! (what a page of it weighs before its key is read)
struct RankedMessage
{
    uint count;
    uint first;
    uint keyBytes;
}

//! @brief The rankings kept, within a budget of bytes. Thread-safe: the runs of one investigation may go on at once
final class MessageRankings
{
    private static struct Entry
    {
        LogReading reading;
        NumbersDigest numbers; // of its set: its numbers not held
        TextsRead texts; // of the records of its reading as it was counted, which may be later ones than when the set was found
        immutable(string)[] per;
        bool least;
        immutable(RankedMessage)[] ranked;
        size_t bytes; // its weight
        ulong asked; // when it was last kept or found, by _clock
    }

    private Entry[] _entries;
    private immutable size_t _budget;
    private size_t _bytes; // of the entries
    private ulong _clock; // counts the keeps and the finds

    //! @param budget - the bytes the rankings kept may weigh in all
    this(size_t budget)
    {
        _budget = budget;
    }

    //! @returns true and in `ranked` the ranking of the messages of `set`, the texts of its log being `texts` (LogSource.textsOf its snapshot),
    //!   apart for each value of the columns `per`, the least frequent first if `least`, if one is kept
    bool find(const ComputedRecords set, in TextsRead texts, const(string)[] per, bool least,
        out immutable(RankedMessage)[] ranked)
    {
        const digest = set.numbers.digest; // outside the lock: one go over the numbers
        synchronized (this)
        {
            const at = indexOf(set.reading, digest, texts, per, least);
            if (at == size_t.max)
                return false;
            _entries[at].asked = ++_clock;
            ranked = _entries[at].ranked;
            return true;
        }
    }

    //! @brief Keeps `ranked`, the ranking of `set` by `texts`, `per` and `least`, in place of one kept of them; past
    //!   the budget the rankings asked for longest ago go; one heavier than the budget alone is not kept
    void keep(const ComputedRecords set, in TextsRead texts, immutable(string)[] per, bool least,
        immutable(RankedMessage)[] ranked)
    {
        import std.algorithm.mutation : remove;

        const bytes = Entry.sizeof + ranked.length * RankedMessage.sizeof;
        const digest = set.numbers.digest; // outside the lock: one go over the numbers
        synchronized (this)
        {
            const at = indexOf(set.reading, digest, texts, per, least);
            if (at != size_t.max)
            {
                _bytes -= _entries[at].bytes;
                _entries = _entries.remove(at);
            }
            if (bytes > _budget)
                return;
            while (_bytes + bytes > _budget) // the one asked for longest ago goes first
            {
                size_t oldest;
                foreach (i, ref e; _entries)
                    if (e.asked < _entries[oldest].asked)
                        oldest = i;
                _bytes -= _entries[oldest].bytes;
                _entries = _entries.remove(oldest);
            }
            _entries ~= Entry(set.reading, digest, texts, per, least, ranked, bytes, ++_clock);
            _bytes += bytes;
        }
    }

    //! @returns how many rankings are kept
    size_t length()
    {
        synchronized (this)
            return _entries.length;
    }

    // The place of the ranking of the set of `reading` and `digest` by `texts`, `per` and `least` among the entries;
    // size_t.max if none. Under the lock
    private size_t indexOf(in LogReading reading, in NumbersDigest digest, in TextsRead texts,
        const(string)[] per, bool least) const
    {
        foreach (i, ref e; _entries)
            if (e.least == least && e.per == per && e.texts == texts && e.numbers == digest
                && sameRecords(e.reading, reading))
                return i;
        return size_t.max;
    }
}

version (unittest)
{
    import log_algebra.log_ref : LogRef;
    import domain.document_id : DocumentId;

    private ComputedRecords setOf(immutable(uint)[] numbers, size_t snapshot = 100)
    {
        import log_algebra.numbers : RecordNumbers;

        return ComputedRecords(LogReading(LogRef(DocumentId(1), 1), snapshot), RecordNumbers.of(numbers));
    }

    private TextsRead textsBy(uint decoding, size_t end = 1000) => TextsRead(decoding, end);

    private immutable(RankedMessage)[] rankingOf(size_t messages)
    {
        auto ranked = new RankedMessage[messages];
        foreach (i, ref m; ranked)
            m = RankedMessage(cast(uint)(messages - i), cast(uint) i);
        return ranked.idup;
    }
}

@("MessageRankings: a ranking found by the same set, its numbers in another array, a clock of its own; not by another")
unittest
{
    auto ranks = new MessageRankings(1 << 20);
    immutable(RankedMessage)[] found;
    assert(!ranks.find(setOf([1, 2, 5]), textsBy(0), null, false, found), "none kept");
    ranks.keep(setOf([1, 2, 5]), textsBy(0), ["app"], false, rankingOf(3));
    assert(ranks.find(setOf([5, 2, 1]), textsBy(0), ["app"], false, found) && found == rankingOf(3) && ranks.length == 1);
    auto clocked = setOf([1, 2, 5]);
    clocked.reading.clock.offset = 3_600_000_000_000;
    assert(ranks.find(clocked, textsBy(0), ["app"], false, found), "a set keeps no clock: the same messages by any");
    assert(!ranks.find(setOf([1, 2]), textsBy(0), ["app"], false, found), "other records");
    assert(!ranks.find(setOf([1, 2, 5], 101), textsBy(0), ["app"], false, found), "a later reading: the log grew");
    assert(!ranks.find(setOf([1, 2, 5]), textsBy(0), ["ecu"], false, found)
        && !ranks.find(setOf([1, 2, 5]), textsBy(0), null, false, found));
    assert(!ranks.find(setOf([1, 2, 5]), textsBy(0), ["app"], true, found), "the least first: another order");
    assert(!ranks.find(setOf([1, 2, 5]), textsBy(1), ["app"], false, found), "decoded by another format since");
    assert(!ranks.find(setOf([1, 2, 5]), textsBy(0, 1010), ["app"], false, found), "more text of the last record since");
    ranks.keep(setOf([1, 2, 5]), textsBy(0), ["app"], false, rankingOf(2));
    assert(ranks.find(setOf([1, 2, 5]), textsBy(0), ["app"], false, found) && found.length == 2 && ranks.length == 1,
        "kept anew");
}

@("MessageRankings: past its budget the ranking asked for longest ago goes; one heavier than the budget alone not kept")
unittest
{
    const one = MessageRankings.Entry.sizeof + 100 * RankedMessage.sizeof;
    auto ranks = new MessageRankings(2 * one + one / 2);
    immutable(RankedMessage)[] found;
    ranks.keep(setOf([1, 2, 3]), textsBy(0), null, false, rankingOf(100));
    ranks.keep(setOf([4, 5, 6]), textsBy(0), null, false, rankingOf(100));
    assert(ranks.find(setOf([1, 2, 3]), textsBy(0), null, false, found), "the first asked for since");
    ranks.keep(setOf([7, 8, 9]), textsBy(0), null, false, rankingOf(100));
    assert(ranks.length == 2 && ranks.find(setOf([1, 2, 3]), textsBy(0), null, false, found)
        && !ranks.find(setOf([4, 5, 6]), textsBy(0), null, false, found)
        && ranks.find(setOf([7, 8, 9]), textsBy(0), null, false, found));
    ranks.keep(setOf([1]), textsBy(0), null, false, rankingOf(1000));
    assert(!ranks.find(setOf([1]), textsBy(0), null, false, found) && ranks.length == 2, "heavier than the budget");
}
