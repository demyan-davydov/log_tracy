//! ReadAhead: the bytes of the records a block of a scan goes over, read from the file in big pieces before the
//! records are decoded. The records are decoded from the mapping of the file (ByteSource.data) all the same: what is
//! read here is dropped, it only leaves the pages in the cache of the system. A file bigger than the memory left for it
//! comes through the mapping a page fault at a time, at a fraction of the speed of its disk
//! (docs/experiments/2026-12-26-quick-filter-time.md). So a hint: what is read here or not changes how long a
//! scan takes, never what it finds.
module domain.index.read_ahead;

import domain.index.record_store : Records;
import log_core.byte_source : ReadableSource;

//! @brief Reads ahead of the records of one block, on its thread. A source that can't be read so (a stream, an archive:
//! ReadableSource), or not on several threads at once (a file on Windows), is left to its mapping. Not copyable: it holds a buffer, taken at the first read
struct ReadAhead
{
    //! The bytes read at a time, at most: what a stop of the scan, and so the window that closes a tab, waits for here, on
    //! every thread of it. A bigger piece reads the whole of a file not in the cache faster (1 MB by 10 %)
    enum size_t defaultPiece = 512 * 1024;
    //! Records are nearly one after another while they lie among this many times as many of the log. A trial
    private enum size_t spread = 4;
    //! How many times what was read since the last new place is read at once while the runs go on. Smaller, long bursts take
    //! more reads; bigger, short ones waste more (docs/experiments/2026-12-26-quick-filter-time.md)
    private enum size_t growth = 4;

    private Records _records;
    private ReadableSource _source; // null: nothing is read
    private size_t _piece;
    private size_t _from, _to; // the bytes [_from, _to) are read, one piece after another
    private size_t _last; // the last record of the run before
    private ubyte* _buffer;

    @disable this(this);

    this(Records records, size_t piece = defaultPiece)
    {
        assert(piece > 0);
        _records = records;
        auto source = records.readableSource;
        _source = source !is null && source.readsInParallel ? source : null;
        _piece = piece;
    }

    ~this() nothrow @nogc
    {
        import core.stdc.stdlib : free;

        free(_buffer);
    }

    //! @brief The records `run` are about to be decoded, in this order: their bytes are read unless they were already.
    //! A run at a new place has its own bytes alone read, as the next one may be elsewhere (the bursts of an app in a
    //! filtered view). While the runs go on from one another, a few records between them left out or not, those after
    //! them are read too: at a time `growth` times what was read since that place, up to a piece, so a burst that ends
    //! soon wastes little. Only of records that follow one another in the log, or nearly so: of others (a view that shows
    //! few of them, the order of the times) most bytes read would be of records nobody asked for
    //! @param left - the records left to the block, `run` included: nothing past them is read, another
    //!   thread reads it
    //! @param stopped - asked before each piece: true ends the reading
    //! @return false if it was stopped: the bytes are not all read, decoding the records would wait for them
    bool before(scope const(size_t)[] run, size_t left, scope bool delegate() stopped)
    {
        import std.algorithm.comparison : max, min;

        if (_source is null || run.length == 0)
            return true;
        const first = run[0], last = run[$ - 1];
        if (last < first || last - first >= spread * run.length)
            return true;
        const start = _records.offsetOf(first), runEnd = _records.endBefore(last + 1);
        const goesOn = _to > _from && start >= _from && (start <= _to || first - _last <= spread);
        if (!goesOn)
            _from = _to = start;
        _last = last;
        const end = goesOn ? _records.endBefore(min(max(first + left, last + 1), _records.length)) : runEnd;
        while (_to < runEnd)
        {
            if (stopped())
                return false;
            const got = read(_to, min(_piece, end - _to, max(runEnd - _to, growth * (_to - _from))));
            if (got == 0)
            {
                _source = null; // no memory, or the file gave no more: the mapping tells of it
                return true;
            }
            _to += got;
        }
        return true;
    }

    // `count` <= _piece bytes from `offset` on, dropped. @return those read
    private size_t read(size_t offset, size_t count) nothrow @nogc
    {
        import core.stdc.stdlib : malloc;

        if (_buffer is null)
            _buffer = cast(ubyte*) malloc(_piece);
        return _buffer is null ? 0 : _source.readAt(offset, _buffer[0 .. count]);
    }
}

version (unittest)
{
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : numberedLines, Reads, storeOf, TestSource;

    private size_t[] recordsFrom(size_t first, size_t count, size_t step = 1)
    {
        auto run = new size_t[count];
        foreach (i, ref record; run)
            record = first + i * step;
        return run;
    }
}

@("ReadAhead: the bytes of a block are read once, in order, before its records are asked for, and none past the block")
unittest
{
    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 1000));
    auto records = storeOf(source).records;
    const from = 100, to = 700, step = 50;
    auto ahead = ReadAhead(records, 1000);
    size_t read = records.offsetOf(from);
    for (size_t first = from; first < to; first += step)
    {
        const before = source.places.length;
        ahead.before(recordsFrom(first, step), to - first, () => false);
        foreach (place; source.places[before .. $])
        {
            assert(place.from == read, "each byte once, one read after another");
            read = place.to;
        }
        assert(read >= records.offsetOf(first + step), "those of the run are read");
    }
    assert(read == records.offsetOf(to), "the next block is read by its own thread");
    assert(source.longest <= 1000);
}

@("ReadAhead: the last records of a log are read to the end of their bytes")
unittest
{
    const text = numberedLines(0, 100);
    auto source = new Reads(cast(const(ubyte)[]) text);
    auto records = storeOf(source).records;
    auto ahead = ReadAhead(records);
    ahead.before(recordsFrom(90, 10), 10, () => false);
    assert(source.places.length == 1);
    assert(source.places[0] == Reads.Read(records.offsetOf(90), text.length));
}

@("ReadAhead: nothing is read for records far from one another, or going back in the log")
unittest
{
    import std.algorithm.mutation : reverse;

    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 5000));
    auto records = storeOf(source).records;
    auto ahead = ReadAhead(records);
    ahead.before(recordsFrom(0, 50, 100), 50, () => false);
    ahead.before(recordsFrom(200, 50).reverse, 50, () => false);
    assert(source.calls == 0);
    ahead.before(recordsFrom(300, 50, 2), 50, () => false);
    assert(source.calls == 1, "every other record: the bytes between them are few");
}

@("ReadAhead: a source that gives fewer bytes than asked, or can't be read so, stops nothing")
unittest
{
    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 1000));
    auto records = storeOf(source).records;
    source.failFrom = records.offsetOf(20);
    auto ahead = ReadAhead(records, 64);
    ahead.before(recordsFrom(10, 50), 90, () => false);
    assert(source.calls > 0, "it tried");
    ahead.before(recordsFrom(60, 40), 40, () => false);

    auto mapped = ReadAhead(storeOf(new TestSource(numberedLines(0, 10))).records);
    mapped.before(recordsFrom(0, 10), 10, () => false);
}

@("ReadAhead: a source that reads for one thread at a time is left to its mapping")
unittest
{
    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 100));
    source.parallel = false;
    auto ahead = ReadAhead(storeOf(source).records);
    assert(ahead.before(recordsFrom(0, 50), 100, () => false) && source.calls == 0);
}

@("ReadAhead: at a new place the bytes of the run alone are read; past the runs that go on from there, by what was read already")
unittest
{
    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 5000));
    auto records = storeOf(source).records;
    auto ahead = ReadAhead(records);
    ahead.before(recordsFrom(100, 50), 1000, () => false);
    ahead.before(recordsFrom(3000, 50), 950, () => false);
    assert(source.places == [Reads.Read(records.offsetOf(100), records.offsetOf(150)),
            Reads.Read(records.offsetOf(3000), records.offsetOf(3050))]);
    size_t past; // the most read past a run
    for (size_t first = 3050; first < 3950; first += 50)
    {
        ahead.before(recordsFrom(first, 50), 3950 - first, () => false);
        const read = source.places[$ - 1].to, asked = records.offsetOf(first + 50);
        assert(read >= asked && read - asked <= ReadAhead.growth * (asked - records.offsetOf(3000)), "a burst that ends here wastes little");
        past = read - asked > past ? read - asked : past;
    }
    assert(past > records.offsetOf(3200) - records.offsetOf(3000), "bigger pieces as the reading goes on");
    assert(source.places[$ - 1].to == records.offsetOf(3950));
}

@("ReadAhead: a few records left out between two runs don't make the second one a new place")
unittest
{
    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 5000));
    auto records = storeOf(source).records;
    auto ahead = ReadAhead(records);
    size_t read = records.offsetOf(0);
    for (size_t first = 0; first < 1000; first += 100) // every other record
    {
        const before = source.places.length;
        ahead.before(recordsFrom(first, 50, 2), (1000 - first) / 2, () => false);
        foreach (place; source.places[before .. $])
        {
            assert(place.from == read, "one read after another, the bytes between the runs too");
            read = place.to;
        }
    }
    assert(source.calls < 10, "in pieces of more than a run");
}

@("ReadAhead: a stop is seen between two pieces, and told")
unittest
{
    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 1000));
    auto ahead = ReadAhead(storeOf(source).records, 64);
    assert(!ahead.before(recordsFrom(0, 200), 200, () => source.calls == 3));
    assert(source.calls == 3);
    assert(ahead.before(recordsFrom(0, 200), 200, () => false), "read to the end");
}
