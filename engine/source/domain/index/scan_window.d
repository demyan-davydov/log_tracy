//! ScanWindow: the bytes the split into records (RecordStore.findRecords) looks at, read from the file
//! in big blocks into a buffer of its own, not through the mapping of the file (ByteSource.data).
//! A file that is bigger than the memory left for it comes through the mapping at about a tenth of
//! the speed of its disk, a page fault at a time; the same file read in blocks keeps up with the disk
//! (docs/experiments/2026-12-16-dlt-read-window.md). The window moves forward only: what the records
//! found before it has left is not read again, the bytes of a record not whole yet are carried to its start.
module domain.index.scan_window;

import domain.index.record_store : Bunch, RecordStore;
import log_core.byte_source : ReadableSource;

//! @brief The window over the bytes of a source read by ReadableSource, owned by the worker of an index.
//! The buffer is allocated at the first use and let go by release() or the window; not copyable.
//! A source that can't be read so (null) is served from its mapping as RecordStore.findRecords does
struct ScanWindow
{
    //! The bytes read at a time. A trial: 4 MB gave the speed of the disk in the measurements
    enum size_t defaultBlock = 4 * 1024 * 1024;
    //! The bytes of the file kept before the place of the scan. A format takes the place of its scan near the
    //! start of its data for the start of the file (a capture's header, a byte order mark: LogFormat.scanRecords),
    //! so the window never starts at the place itself, but this much of what is before it, as the whole data does
    enum size_t lead = 64;
    //! The bytes a bunch of records may use that are left in the window before the next block is read:
    //! a record is seldom longer, one that is makes the window grow (findRecords). A trial too
    enum size_t defaultAhead = 256 * 1024;
    //! The bytes past the place of the scan the window grows to for a record it can't see the end of: more
    //! than a record of any format but a rare block of a capture, which the mapping serves (findRecords). A trial too
    enum size_t defaultLimit = 64 * 1024 * 1024;

    private ReadableSource _source; // null: the mapping serves
    private ubyte* _buffer;
    private size_t _room; // the bytes the buffer holds
    private size_t _base; // the place in the source of _buffer[0]
    private size_t _have; // the bytes of the source from _base that the buffer holds
    private size_t _block;
    private size_t _ahead;
    private size_t _limit;
    private size_t _mappedFrom = size_t.max; // the place of the scan where the limit was reached: the mapping serves it

    @disable this(this);

    //! @param source - what the bytes are read from, null if it can't be read so
    //! @param block - the bytes read at a time
    //! @param ahead - the bytes left past the place of the scan that a block is read before; a record
    //!   longer than the window grows it, whatever these are
    //! @param limit - the bytes past the place of the scan the window holds at most
    this(ReadableSource source, size_t block, size_t ahead = defaultAhead, size_t limit = defaultLimit)
    {
        assert(block > 0);
        _source = source;
        _block = block;
        _ahead = ahead;
        _limit = limit;
    }

    ~this() nothrow @nogc
    {
        release();
    }

    //! Lets the buffer go: the next call reads it anew. For the end of a pass, so a window that grew for
    //! a long record doesn't hold the memory while the log is not scanned
    void release() nothrow @nogc
    {
        import core.stdc.stdlib : free;

        free(_buffer);
        _buffer = null;
        _room = _base = _have = 0;
    }

    //! @brief Finds the records of `store` after what it has scanned, as RecordStore.findRecords does over
    //! the whole data, in the bytes of the source up to `tail`: the next block is read when the window holds
    //! too few of them. Nothing found and nothing passed over means the bytes up to `tail` hold no record
    //! yet: a record still to come (the same as of RecordStore.findRecords), or one unfinished, with the part of it
    //! to read (Bunch.unfinishedEnd, RecordStore.findUnfinished). A record the window can't hold
    //! (`limit`) is looked for in the mapping, as it is with no source to read
    //! @param tail - where the bytes of the source end: the length of what it holds (ByteSource.State.tail)
    //! @param final_ - no more bytes will come after `tail`
    //! @throws TrTextException if the buffer can't be had
    Bunch findRecords(const RecordStore store, size_t tail, bool final_)
    {
        const from = store.scannedBytes;
        // A place where a record was too long for the window is not read up to the limit again by every pass
        if (_source is null || from == _mappedFrom)
            return findMapped(store, tail, final_);
        bool more = false; // the window held no whole record: a larger one
        for (;;)
        {
            const reaches = fill(from, tail, more); // the window ends where the bytes do (or the source gave no more)
            // The bytes up to the tail only: a window kept from before may hold more of them
            const held = tail > _base ? (tail - _base < _have ? tail - _base : _have) : 0;
            auto bunch = store.findRecords(_buffer[0 .. held], _base, final_ && reaches);
            // Not where the source gave fewer bytes than the tail tells of: what is there may close the record
            if (!final_ && _base + held == tail)
                store.findUnfinished(_buffer[0 .. held], _base, bunch);
            // Nothing found and nothing passed over, short of the end: the record may need more bytes
            const needsMore = !reaches && bunch.found.count == 0 && bunch.found.next == from && !bunch.end;
            if (!needsMore)
                return bunch;
            if (store.lost)
                return bunch; // what is read from now on is zeros: the pass ends by the lost source (LogIndex.scanOffsets)
            if (pastFrom(from) >= _limit)
            {
                release(); // a record this long is none the window should hold: the mapping tells
                _mappedFrom = from;
                return findMapped(store, tail, final_);
            }
            more = true;
        }
    }

    // findRecords in the mapping of the source
    private static Bunch findMapped(const RecordStore store, size_t tail, bool final_)
    {
        const data = store.data[0 .. tail];
        auto bunch = store.findRecords(data, final_);
        if (!final_)
            store.findUnfinished(data, 0, bunch);
        return bunch;
    }

    //! @brief Makes the window hold the bytes from `from` on: reads the next block when it holds too few
    //! of them (or `more`), the bytes before `from` it let go
    //! @return true if the window ends where the bytes do: it holds them to `tail`, or the source gave no
    //! more before it (its medium is gone, which the state of the source tells), so there is no waiting for them
    private bool fill(size_t from, size_t tail, bool more)
    {
        import core.stdc.string : memmove;

        const kept = from < lead ? from : lead; // the bytes before `from` it keeps
        if (from < _base || from > _base + _have)
        {
            _base = from - kept; // a place the window doesn't reach: it begins anew
            _have = 0;
        }
        if (_base + _have >= tail)
            return true;
        if (!more && pastFrom(from) >= _ahead)
            return false;

        // The bytes before `from` go but the lead: it moves the window on
        if (from - _base > kept)
        {
            const gone = from - _base - kept;
            memmove(_buffer, _buffer + gone, _have - gone);
            _have -= gone;
            _base += gone;
        }
        const want = _block < tail - (_base + _have) ? _block : tail - (_base + _have);
        reserve(_have + want);
        size_t got = 0;
        while (got < want)
        {
            const n = _source.readAt(_base + _have + got, _buffer[_have + got .. _have + want]);
            if (n == 0)
            {
                _have += got;
                return true; // fewer bytes than the tail tells of: nothing more to wait for
            }
            got += n;
        }
        _have += got;
        return _base + _have >= tail;
    }

    //! The bytes the window holds from `from` on: none if it holds none that far (a window just begun
    //! at the lead before `from`, which holds no byte of it yet)
    private size_t pastFrom(size_t from) const pure nothrow @nogc @safe
    {
        const end = _base + _have;
        return end > from ? end - from : 0;
    }

    //! The buffer holds `bytes` at least; what it holds is kept
    private void reserve(size_t bytes)
    {
        import core.stdc.stdlib : realloc;
        import utils.tr_text : TrTextException, trText;

        if (bytes <= _room)
            return;
        size_t room = _room ? _room : _block + _ahead + lead; // what a block, the carried bytes and the lead take
        while (room < bytes)
            room *= 2;
        auto grown = cast(ubyte*) realloc(_buffer, room);
        if (grown is null)
            throw new TrTextException(trText("the offset index can't grow: too many records or not enough memory"));
        _buffer = grown;
        _room = room;
    }
}

version (unittest)
{
    import domain.index.test_store : ContinuedLines, Reads, TestSource, storeOf;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : BuildV1;
    import formats.generator.generator : GenFormat, GenOptions, generateLog;
    import formats.registry : detectFormat;
    import log_core.log_format : LogFormat;

    //! The records of `store` found through `window` and appended, as a pass does it
    private void scanThrough(RecordStore store, ref ScanWindow window, bool final_)
    {
        for (;;)
        {
            const tail = store.data.length;
            const bunch = window.findRecords(store, tail, final_);
            const waits = bunch.found.count == 0 && bunch.found.next == store.scannedBytes && !bunch.end;
            if (!waits || bunch.unfinishedEnd != 0)
                assert(store.append(bunch));
            if (waits)
                return;
            if (store.scannedBytes == tail && !(final_ && store.holding))
                return;
        }
    }

    private struct Corpus
    {
        string name;
        const(ubyte)[] data;
        LogFormat format;
    }

    private ubyte[] generated(GenFormat format, ulong count, ulong seed, void delegate(ref GenOptions) tune = null)
    {
        GenOptions o;
        o.format = format;
        o.count = count;
        o.seed = seed;
        if (tune !is null)
            tune(o);
        ubyte[] data;
        generateLog(o, (const(ubyte)[] bytes) { data ~= bytes; });
        return data;
    }

    //! The logs of every kind a window must cut into the same records as the whole data is
    private Corpus[] corpora()
    {
        import std.random : Mt19937, uniform;

        Corpus[] all;
        foreach (seed; [1, 2])
        {
            const broken = seed == 2 ? 0.08 : 0.0;
            auto dlt = generated(GenFormat.dlt, 500, seed, (ref o) { o.corrupt = broken; o.payloadMax = 2000; o.truncate = true; });
            all ~= Corpus("dlt", dlt, detectFormat("x.dlt", dlt));
            auto dltV2 = generated(GenFormat.dltV2, 300, seed, (ref o) { o.corrupt = broken; o.truncate = true; });
            all ~= Corpus("dlt v2", dltV2, detectFormat("x.dlt", dltV2));
            auto text = generated(GenFormat.text, 600, seed, (ref o)
            {
                o.corrupt = broken;
                o.multiline = 0.3;
                o.invalidUtf8 = 0.05;
                o.truncate = true;
            });
            all ~= Corpus("text", text, detectFormat("x.log", text));
            auto pcap = generated(GenFormat.pcap, 200, seed, (ref o) { o.payloadMax = 3000; o.someipTp = 0.4; o.reorder = 0.2; });
            all ~= Corpus("pcap", pcap, detectFormat("x.pcap", pcap));
            auto pcapng = generated(GenFormat.pcapng, 200, seed, (ref o) { o.payloadMax = 3000; o.tcp = 0.5; });
            all ~= Corpus("pcapng", pcapng, detectFormat("x.pcapng", pcapng));
        }

        // Records told by a template of the lines, those of a stack trace after them
        string traced;
        foreach (i; 0 .. 400)
        {
            traced ~= "2026-10-24 07:56:46." ~ ["001", "120", "500"][i % 3] ~ " [io] INFO net: up\n";
            foreach (_; 0 .. i % 5)
                traced ~= "\tat a.stack.frame(File)\n";
        }
        auto custom = detectFormat("x.log", cast(const(ubyte)[]) traced);
        assert(custom.info.id == "custom-text");
        all ~= Corpus("custom text", cast(const(ubyte)[]) traced, custom);

        // Zeros of a file lost to its end, and bytes of nothing, between the messages
        auto base = generated(GenFormat.dlt, 400, 3);
        Mt19937 rng;
        ubyte[] noise = new ubyte[](50_000);
        foreach (ref b; noise)
            b = cast(ubyte) uniform(0, 256, rng);
        const middle = base.length / 2;
        const messy = base[0 .. middle] ~ new ubyte[](300_000) ~ noise ~ base[middle .. $];
        all ~= Corpus("dlt with zeros and noise", messy, detectFormat("x.dlt", base));

        // A message that carries a whole log of the same kind in its payload
        auto inner = generated(GenFormat.dlt, 80, 4);
        BuildV1 outer;
        outer.payload = inner;
        auto nested = base[0 .. middle] ~ outer.bytes ~ base[middle .. $];
        all ~= Corpus("dlt in dlt", nested, detectFormat("x.dlt", base));
        // The same one whole, a record after it: with no arguments, and one that isn't verbose
        foreach (verbose; [true, false])
        {
            outer.verbose = verbose;
            all ~= Corpus("a whole dlt in dlt", base ~ outer.bytes ~ base, detectFormat("x.dlt", base));
        }

        // Messages with no storage header
        ubyte[] stream;
        foreach (i; 0 .. 300)
        {
            BuildV1 r;
            r.storage = false;
            r.counter = cast(ubyte) i;
            r.payload = new ubyte[](i % 7 * 90 + 4);
            stream ~= r.bytes;
        }
        all ~= Corpus("dlt without storage header", stream, new DltFormat(false));

        // Lines of UTF-16 with a byte order mark
        import std.array : appender;
        import std.conv : to;
        import std.utf : toUTF16;

        ubyte[] utf16 = [0xFF, 0xFE];
        foreach (i; 0 .. 500)
            foreach (unit; ("line " ~ i.to!string ~ " of text\n").toUTF16)
                utf16 ~= [cast(ubyte) unit, cast(ubyte)(unit >> 8)];
        all ~= Corpus("text in UTF-16", utf16, detectFormat("x.log", utf16));
        return all;
    }

    private enum size_t[2][] windows = [[64, 16], [100, 33], [1000, 300], [4096, 1024], [1 << 20, 1 << 18]];
}

@("ScanWindow: the offsets of the records through a window of any size are those of the whole data")
unittest
{
    import std.conv : to;

    foreach (corpus; corpora)
    {
        auto reference = storeOf(new TestSource(cast(string) corpus.data), corpus.format);
        assert(reference.length > 0, corpus.name ~ ": a log with records");
        foreach (size; windows)
        {
            auto source = new Reads(corpus.data);
            auto store = new RecordStore(source, corpus.format);
            auto window = ScanWindow(source, size[0], size[1]);
            scanThrough(store, window, true);
            const label = corpus.name ~ ", window " ~ size[0].to!string ~ "/" ~ size[1].to!string;
            assert(store.length == reference.length, label ~ ": " ~ store.length.to!string ~ " records, "
                ~ reference.length.to!string ~ " expected");
            assert(store.scannedBytes == reference.scannedBytes, label ~ ": the bytes scanned");
            foreach (i; 0 .. store.length)
                assert(store.records.offsetOf(i) == reference.records.offsetOf(i), label ~ ": the record " ~ i.to!string);
            assert(source.total >= corpus.data.length, label ~ ": the bytes are read by readAt, not through the mapping");
        }
    }
}

@("ScanWindow: every byte is read once, in blocks, and no more than the window holds at a time")
unittest
{
    import std.conv : to;

    string text;
    foreach (i; 0 .. 4000)
        text ~= "line " ~ i.to!string ~ "\n";
    auto source = new Reads(cast(const(ubyte)[]) text);
    auto store = new RecordStore(source, detectFormat("x.log", source.bytes));
    auto window = ScanWindow(source, 4096, 1024);
    scanThrough(store, window, true);
    assert(store.length == 4000);
    assert(source.total == text.length, "no byte is read twice: " ~ source.total.to!string);
    assert(source.longest <= 4096 && source.calls >= text.length / 4096, "in blocks of 4096 at most");
}

@("ScanWindow: a record longer than the window makes it grow")
unittest
{
    import std.conv : to;

    BuildV1 big;
    big.payload = new ubyte[](40_000);
    BuildV1 small;
    small.payload = [1, 2, 3];
    const data = small.bytes ~ big.bytes ~ small.bytes;
    auto source = new Reads(data);
    auto store = new RecordStore(source, new DltFormat());
    auto window = ScanWindow(source, 256, 64);
    scanThrough(store, window, true);
    assert(source.total >= data.length, "the long one read by the window, not through the mapping");
    assert(store.length == 3, store.length.to!string);
    assert(store.records.offsetOf(1) == small.bytes.length && store.records.offsetOf(2) == small.bytes.length + big.bytes.length);
}

@("ScanWindow: a record cut by the end of the bytes waits for its rest, which comes in a later pass")
unittest
{
    import std.conv : to;

    BuildV1 a;
    a.payload = new ubyte[](300);
    const whole = a.bytes ~ a.bytes ~ a.bytes;
    const cut = a.bytes.length * 2 + 100; // the third is cut
    auto source = new Reads(whole[0 .. cut]);
    source.complete = false;
    auto store = new RecordStore(source, new DltFormat());
    auto window = ScanWindow(source, 128, 32);
    scanThrough(store, window, false);
    assert(store.length == 2 && store.scannedBytes == a.bytes.length * 2, "the cut one is not taken");

    source.bytes = whole.dup; // the rest came
    scanThrough(store, window, false);
    assert(store.length == 3, store.length.to!string);
    assert(store.records.offsetOf(2) == a.bytes.length * 2);
}

@("ScanWindow: a source that gives no more bytes before its tail ends the scan, it doesn't wait for them")
unittest
{
    string text;
    foreach (i; 0 .. 100)
        text ~= "some line of the log\n";
    auto source = new Reads(cast(const(ubyte)[]) text);
    source.failFrom = 500; // the medium is gone from there
    auto store = new RecordStore(source, detectFormat("x.log", source.bytes));
    auto window = ScanWindow(source, 128, 32);
    // A pass stops by the state of the source (unreadable) once it has none; here the calls end by themselves
    foreach (round; 0 .. 200)
    {
        const bunch = window.findRecords(store, source.bytes.length, true);
        if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
            break;
        assert(store.append(bunch));
        assert(round < 199, "it goes on past what the source has");
    }
    assert(store.length > 0 && store.length < 100);
}

@("ScanWindow: a record the format can't tell the end of doesn't make the window hold the file: past its limit the mapping serves")
unittest
{
    import std.conv : to;

    // A capture whose packet claims more than a packet may hold: the format waits at it, as for a record to come
    auto good = generated(GenFormat.pcap, 20, 1, (ref o) { o.payloadMax = 200; });
    ubyte[] broken = new ubyte[](16);
    broken[8 .. 12] = [0xFF, 0xFF, 0xFF, 0x7F]; // the captured length
    const data = good ~ broken ~ new ubyte[](2_000_000);
    auto source = new Reads(data);
    source.complete = false;
    auto store = new RecordStore(source, detectFormat("x.pcap", good));
    auto window = ScanWindow(source, 4096, 1024, 64 * 1024);
    scanThrough(store, window, false);
    assert(store.length == 20, store.length.to!string);
    assert(source.total < good.length + 64 * 1024 + 2 * 4096, "the window stopped at its limit: " ~ source.total.to!string);

    // The file grows, the record is still the same: the mapping serves from the start, nothing is read again
    const read = source.total;
    source.bytes ~= new ubyte[](100_000);
    scanThrough(store, window, false);
    assert(source.total == read, "a place where the limit was reached is not read again: " ~ (source.total - read).to!string);
    assert(store.length == 20);
}

@("ScanWindow: a window let go (the end of a pass) goes on reading in blocks from where the scan is")
unittest
{
    import std.conv : to;

    string text;
    foreach (i; 0 .. 4000)
        text ~= "line " ~ i.to!string ~ "\n";
    auto source = new Reads(cast(const(ubyte)[]) text);
    auto store = new RecordStore(source, detectFormat("x.log", source.bytes));
    auto window = ScanWindow(source, 4096, 1024);
    while (store.scannedBytes < text.length / 2)
    {
        const bunch = window.findRecords(store, text.length, true);
        assert(store.append(bunch));
    }
    window.release();
    const at = store.scannedBytes, before = source.total;
    scanThrough(store, window, true);
    assert(store.length == 4000);
    assert(source.total - before >= text.length - at, "the rest is read by the window, not served by the mapping: "
        ~ (source.total - before).to!string);
    assert(source.longest <= 4096, "in blocks");
}

@("ScanWindow: a source lost under the window stops its growth, it doesn't read the zeros up to the limit")
unittest
{
    import std.conv : to;

    // A capture block of nothing: no format finds an end of it, so the window would grow
    auto good = generated(GenFormat.pcapng, 20, 1, (ref o) { o.payloadMax = 200; });
    const data = good ~ new ubyte[](2_000_000);
    auto source = new Reads(data);
    source.complete = false;
    source.lostFrom = good.length;
    auto store = new RecordStore(source, detectFormat("x.pcapng", good));
    auto window = ScanWindow(source, 4096, 1024, 1024 * 1024);
    scanThrough(store, window, false);
    assert(store.lost, "the source says it is lost");
    assert(source.total < good.length + 4 * 4096, "no more zeros are read once it is lost: " ~ source.total.to!string);
}

@("ScanWindow: the unfinished record is found at the end of the source, through a window of any size and with no window")
unittest
{
    import std.conv : to;

    string text;
    foreach (i; 0 .. 50)
        text ~= "10:" ~ (i + 10).to!string ~ " line\n goes on\n";
    foreach (size; windows)
        foreach (windowed; [true, false])
        {
            auto source = new Reads(cast(const(ubyte)[]) text);
            source.complete = false;
            auto store = new RecordStore(source, new ContinuedLines());
            auto window = ScanWindow(windowed ? source : null, size[0], size[1]);
            const label = size[0].to!string ~ (windowed ? "" : ", mapped");
            scanThrough(store, window, false);
            assert(store.length == 50 && store.records.endBefore(50) == text.length, label);

            source.bytes ~= cast(const(ubyte)[]) " and on\n par";
            window.release();
            scanThrough(store, window, false);
            assert(store.length == 50 && store.records.endBefore(50) == text.length + 8, label);
        }
}

@("ScanWindow: a record too long for the window is shown unfinished from the mapping")
unittest
{
    string text = "10:00 one\n10:01 two\n";
    foreach (_; 0 .. 100)
        text ~= " goes on\n";
    auto source = new Reads(cast(const(ubyte)[]) text);
    source.complete = false;
    auto store = new RecordStore(source, new ContinuedLines());
    auto window = ScanWindow(source, 64, 16, 128);
    scanThrough(store, window, false);
    assert(store.length == 2 && store.records.endBefore(2) == text.length);
}

@("ScanWindow: a source that gives fewer bytes than it tells of shows no unfinished record cut there")
unittest
{
    enum text = "10:00 one\n10:01 two\n goes on\n and on\n";
    auto source = new Reads(cast(const(ubyte)[]) text);
    source.complete = false;
    source.failFrom = 30; // after the line " goes on"
    auto store = new RecordStore(source, new ContinuedLines());
    auto window = ScanWindow(source, 64, 16);
    scanThrough(store, window, false);
    assert(store.length == 1);
}
