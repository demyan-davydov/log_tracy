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
//! ReadableSource) is left to its mapping. Not copyable: it holds a buffer, taken at the first read
struct ReadAhead
{
    //! The bytes read at a time, at most. As ScanWindow's block: on a log of 15 GB faster than 1 MB or 256 KB, on one in the
    //! cache the same
    enum size_t defaultPiece = 4 * 1024 * 1024;
    //! Records of a run are nearly one after another while they lie among this many times as many of the log. A trial
    private enum size_t spread = 4;

    private Records _records;
    private ReadableSource _source; // null: nothing is read
    private size_t _piece;
    private size_t _from, _to; // the bytes [_from, _to) are read
    private ubyte* _buffer;

    @disable this(this);

    this(Records records, size_t piece = defaultPiece)
    {
        assert(piece > 0);
        _records = records;
        _source = records.readableSource;
        _piece = piece;
    }

    ~this() nothrow @nogc
    {
        import core.stdc.stdlib : free;

        free(_buffer);
    }

    //! @brief The records `run` are about to be decoded, in this order: their bytes are read unless they were already,
    //! and with them those of the records after them up to a piece. Only of records that follow one another in the
    //! log, or nearly so: of others (a view that shows few of them, the order of the times) most bytes read would be
    //! of records nobody asked for
    //! @param left - the records left to the block, `run` included: nothing past them is read, another
    //!   thread reads it
    void before(scope const(size_t)[] run, size_t left) nothrow @nogc
    {
        import std.algorithm.comparison : max, min;

        if (_source is null || run.length == 0)
            return;
        const first = run[0], last = run[$ - 1];
        if (last < first || last - first >= spread * run.length)
            return;
        const start = _records.offsetOf(first), runEnd = _records.endBefore(last + 1);
        if (start < _from || start > _to)
            _from = _to = start;
        if (runEnd <= _to)
            return;
        const end = _records.endBefore(min(max(first + left, last + 1), _records.length));
        while (_to < runEnd)
        {
            const got = read(_to, min(_piece, end - _to));
            if (got == 0)
            {
                _source = null; // no memory, or the file gave no more: the mapping tells of it
                return;
            }
            _to += got;
        }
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
        ahead.before(recordsFrom(first, step), to - first);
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
    ahead.before(recordsFrom(90, 10), 10);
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
    ahead.before(recordsFrom(0, 50, 100), 50);
    ahead.before(recordsFrom(200, 50).reverse, 50);
    assert(source.calls == 0);
    ahead.before(recordsFrom(300, 50, 2), 50);
    assert(source.calls == 1, "every other record: the bytes between them are few");
}

@("ReadAhead: a source that gives fewer bytes than asked, or can't be read so, stops nothing")
unittest
{
    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 1000));
    auto records = storeOf(source).records;
    source.failFrom = records.offsetOf(20);
    auto ahead = ReadAhead(records, 64);
    ahead.before(recordsFrom(10, 50), 90);
    assert(source.calls > 0, "it tried");
    ahead.before(recordsFrom(60, 40), 40);

    auto mapped = ReadAhead(storeOf(new TestSource(numberedLines(0, 10))).records);
    mapped.before(recordsFrom(0, 10), 10);
}
