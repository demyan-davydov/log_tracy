//! Stores of records over bytes in memory, for the tests of what reads records: a source that
//! grows and may be lost, one read as a file is that tells its reads (Reads), one that keeps only its last bytes (a stream's ring), a store of lines
//! of any format scanned to its end, a format whose times hold the thread reading them (GatedTimes), one that counts the
//! payloads it decodes (AppLines), one whose last record is read while it may still grow (ContinuedLines); a filter by a text of the payload that may hold
//! its thread (PayloadFilter); and a block of a scan alone (inABlock). Compiled for the unittests only.
module domain.index.test_store;

version (unittest):

import domain.index.record_store : RecordStore;
import domain.index.time_summary : TimeSummaryOptions;
import log_core.byte_source : ByteSource, ReadableSource, RingSource;
import log_core.log_format : LogFormat;
import utils.parallel_scan : ScanStop;

//! @brief Runs `block` as the one block of a scan: it is given what only a scan makes, the stop. Returns
//! once it is done; what it throws reaches the caller
void inABlock(scope void delegate(ScanStop stop) block)
{
    import utils.parallel_scan : parallelFold;

    parallelFold!size_t(1, 1, (size_t lo, size_t hi, ScanStop stop) {
        block(stop);
        return size_t(0);
    }, (size_t done, ref size_t part) => true);
}

//! @brief Bytes in memory that may grow and may be lost. A slice given stays readable: what
//! is written later goes to a new array, the old one is kept by the GC
final class TestSource : ByteSource
{
    private const(ubyte)[] _data;
    private shared bool _complete = true;
    private shared bool _lost;

    this(string text = null)
    {
        _data = cast(const(ubyte)[]) text;
    }

    //! @brief Adds `text` at the end
    void write(string text)
    {
        _data = _data ~ cast(const(ubyte)[]) text;
    }

    //! @brief Puts `text` in place of the bytes from `offset` on
    void writeOver(size_t offset, string text)
    {
        _data = _data[0 .. offset] ~ cast(const(ubyte)[]) text;
    }

    //! @brief Whether more bytes are waited for: false, a record cut by the end is waited for
    void complete(bool done) nothrow @nogc
    {
        import core.atomic : atomicStore;

        atomicStore(_complete, done);
    }

    //! @brief The bytes can't be read any more, from now on; any thread
    void lose() nothrow @nogc
    {
        import core.atomic : atomicStore;

        atomicStore(_lost, true);
    }

    override const(ubyte)[] data() const pure nothrow @nogc => _data;

    override bool isStream() const pure nothrow @nogc => false;

    override State state() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        // The flow before the bytes (ByteSource.state)
        const flow = atomicLoad(_complete) ? Flow.ended : Flow.expectsMore;
        const lost = atomicLoad(_lost);
        return State(_data.length, flow, lost ? Link.disconnected : Link.online, lost);
    }

    override void close() nothrow @nogc {}
}

//! @brief Bytes in memory that readAt reads as a file's (ReadableSource), and what was read so: how many reads, their
//! bytes, the longest, where each of the first ones was. Read by one thread
final class Reads : ByteSource, ReadableSource
{
    ubyte[] bytes;
    bool complete = true;
    static struct Read
    {
        size_t from, to; // the bytes [from, to)
    }

    size_t calls, total, longest;
    private Read[64] _places;
    size_t failFrom = size_t.max; // from there on a read gives nothing: the medium is gone
    size_t lostFrom = size_t.max; // from there on a read gives zeros and the source is lost, as a file's is
    bool lost;
    bool parallel = true; // readsInParallel

    this(const(ubyte)[] bytes)
    {
        this.bytes = bytes.dup;
    }

    //! Where the reads were, in their order: the first 64
    const(Read)[] places() const pure nothrow @nogc return
        => _places[0 .. calls < _places.length ? calls : _places.length];

    override const(ubyte)[] data() const pure nothrow @nogc => bytes;
    override bool isStream() const pure nothrow @nogc => false;
    override State state() const nothrow @nogc
        => State(bytes.length, complete ? Flow.ended : Flow.expectsMore, Link.online, lost);
    override void close() nothrow @nogc {}

    override bool readsInParallel() const pure nothrow @nogc => parallel;

    override size_t readAt(size_t offset, scope ubyte[] into) nothrow @nogc
    {
        if (offset >= bytes.length || offset >= failFrom)
            return 0;
        size_t count = into.length < bytes.length - offset ? into.length : bytes.length - offset;
        if (calls < _places.length)
            _places[calls] = Read(offset, offset + count);
        if (offset + count > lostFrom)
        {
            lost = true;
            const good = lostFrom > offset ? lostFrom - offset : 0;
            into[0 .. good] = bytes[offset .. offset + good];
            into[good .. count] = 0;
            ++calls;
            total += count;
            return count;
        }
        if (failFrom - offset < count)
            count = failFrom - offset;
        into[0 .. count] = bytes[offset .. offset + count];
        ++calls;
        total += count;
        if (count > longest)
            longest = count;
        return count;
    }
}

//! @brief Bytes in memory written in parts, which keep only some of them (RingSource): its limit is
//! set by the test (0 at first: every one), its head is what it was told to release
final class RingMemory : ByteSource, RingSource
{
    override bool isStream() const pure nothrow @nogc => true;

    private ubyte[] _room;
    private shared size_t _length;
    shared size_t head; // released
    shared size_t ringLimit; // limit()
    shared bool stopped; // told to take no more
    shared bool isLost;

    //! @param head - released before: the bytes before it are zeros, a capture whose head went
    this(size_t room, size_t head = 0)
    {
        _room = new ubyte[room];
        _length = head;
        this.head = head;
    }

    void write(const(ubyte)[] bytes)
    {
        import core.atomic : atomicLoad, atomicStore;

        const length = atomicLoad(_length);
        _room[length .. length + bytes.length] = bytes;
        atomicStore(_length, length + bytes.length);
    }

    override const(ubyte)[] data() const pure nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return _room[0 .. atomicLoad(_length)];
    }

    override State state() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        const lost = atomicLoad(isLost);
        const ended = atomicLoad(stopped);
        auto state = State(data.length, ended ? Flow.ended : Flow.expectsMore,
            lost || ended ? Link.disconnected : Link.online, lost);
        state.head = atomicLoad(head);
        return state;
    }

    override void close() nothrow @nogc
    {
    }

    override size_t limit() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(ringLimit);
    }

    override void release(size_t head) nothrow @nogc
    {
        import core.atomic : atomicLoad, atomicStore;

        if (head > atomicLoad(this.head))
            atomicStore(this.head, head);
    }

    override void stopTaking() nothrow
    {
        import core.atomic : atomicStore;

        atomicStore(stopped, true);
    }
}

//! @brief Finds the records of the bytes `store` has not scanned yet and appends them
//! @param final_ - false: as of a file, whose last record may still grow and waits
void scanRest(RecordStore store, bool final_ = true)
{
    for (;;)
    {
        auto bunch = store.findRecords(store.data, final_);
        if (!final_)
            store.findUnfinished(store.data, 0, bunch);
        // No more: a bunch of none may have skipped bytes that are no record
        const last = bunch.found.count == 0 && bunch.found.next == store.scannedBytes;
        if (!last || bunch.unfinishedEnd != 0)
            assert(store.append(bunch));
        if (last)
            break;
    }
}

//! @returns a store of the text of `source` read by `format` (plain text if null), scanned to its end
RecordStore storeOf(ByteSource source, LogFormat format = null, TimeSummaryOptions times = TimeSummaryOptions.init)
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(source, format is null ? new PlainTextFormat() : format, times);
    scanRest(store);
    return store;
}

//! @returns a store of `lines` lines "line <i>", " seven" after those divisible by 7
RecordStore storeOf(size_t lines)
{
    return storeOf(new TestSource(numberedLines(0, lines)));
}

//! Lines of plain text, but one that starts with "unreadable" is not decoded: a record a format finds and can't read
final class UnreadableLines : imported!"log_core.text.text_format".TextFormat
{
    import log_core.log_format : ColumnInfo, ColumnKind, FormatInfo;
    import log_core.log_message : LogMessage, TimeKind;

    private static immutable ColumnInfo[] _columns = [ColumnInfo("payload", "Text", ColumnKind.Payload)];

    this() pure nothrow @nogc @safe
    {
        super(false);
    }

    override FormatInfo info() const pure nothrow @nogc => FormatInfo("unreadable", "Unreadable lines", "TXT");

    override const(ColumnInfo)[] columns() const pure nothrow @nogc => _columns;

    protected override bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
        => false;

    protected override bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc
    {
        import std.algorithm.searching : startsWith;

        msg.beginRecord();
        return !text.startsWith("unreadable") && decodeAsPlainText(msg, text);
    }
}

//! Lines "<seconds> <app> <text>", which leave the payload empty for a message that needs none (LogMessage.needsPayload)
//! and count the payloads decoded: a reader of the payload that told it needs none finds no text
final class AppLines : imported!"log_core.text.text_format".TextFormat
{
    import log_core.log_format : ColumnInfo, ColumnKind, FormatInfo;
    import log_core.log_message : LogMessage, TimeKind;

    private static immutable ColumnInfo[] _columns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        ColumnInfo("app", "App", ColumnKind.Text, 0),
        ColumnInfo("payload", "Text", ColumnKind.Payload),
    ];
    private shared(size_t)* _payloads;

    this() pure nothrow @safe
    {
        super(false);
        _payloads = new shared size_t;
    }

    //! @returns how many payloads were decoded since the last call
    size_t takePayloads()
    {
        import core.atomic : atomicExchange;

        return atomicExchange(_payloads, size_t(0));
    }

    override FormatInfo info() const pure nothrow @nogc => FormatInfo("app-lines", "App lines", "TXT");

    override const(ColumnInfo)[] columns() const pure nothrow @nogc => _columns;

    protected override bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
    {
        size_t digits;
        for (; digits < line.length && line[digits] >= '0' && line[digits] <= '9'; ++digits)
            ns = ns * 10 + (line[digits] - '0');
        ns *= 1_000_000_000;
        if (digits)
            kind = TimeKind.Absolute;
        return digits > 0;
    }

    protected override bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc
    {
        import core.atomic : atomicOp;
        import std.string : indexOf;

        msg.beginRecord();
        timeOfText(text, msg.timeNs, msg.timeKind);
        const app = text[text.indexOf(' ') + 1 .. $];
        const end = app.indexOf(' ');
        msg.setText(0, app[0 .. end]);
        if (!msg.needsPayload)
            return true;
        atomicOp!"+="(*cast(shared(size_t)*) _payloads, 1);
        return decodeAsPlainText(msg, app[end + 1 .. $]);
    }
}

//! Lines "<hh>:<mm> <text>", a time of a day with no date; a line that starts with a space goes on with the record before
//! it. The last record is read up to its last line break while it may still grow (UnfinishedRecordFormat)
final class ContinuedLines : imported!"log_core.text.text_format".TextFormat,
    imported!"log_core.log_format".UnfinishedRecordFormat
{
    import log_core.log_format : ColumnInfo, ColumnKind, FormatInfo;
    import log_core.log_message : LogMessage, noYearStart, TimeKind;

    private static immutable ColumnInfo[] _columns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.LocalNoDate),
        ColumnInfo("payload", "Text", ColumnKind.Payload),
    ];

    this() pure nothrow @nogc @safe
    {
        super(true);
    }

    override FormatInfo info() const pure nothrow @nogc => FormatInfo("continued-lines", "Continued lines", "TXT");

    override const(ColumnInfo)[] columns() const pure nothrow @nogc => _columns;

    override size_t shownEnd(const(ubyte)[] data, size_t offset) const nothrow @nogc
    {
        // The record is unfinished: every whole line after its start goes on with it
        size_t end = data.length;
        while (end > offset && data[end - 1] != '\n')
            --end;
        return end > offset ? end : 0;
    }

    protected override bool isRecordStart(const(char)[] line) const nothrow @nogc
        => line.length == 0 || line[0] != ' ';

    protected override bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
    {
        if (line.length < 6 || line[2] != ':' || line[5] != ' ')
            return false;
        const minutes = ((line[0] - '0') * 10 + line[1] - '0') * 60 + (line[3] - '0') * 10 + line[4] - '0';
        ns = noYearStart + minutes * 60_000_000_000L;
        kind = TimeKind.LocalNoDate;
        return true;
    }

    protected override bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc
    {
        msg.beginRecord();
        const timed = timeOfText(text, msg.timeNs, msg.timeKind);
        return decodeAsPlainText(msg, timed ? text[6 .. $] : text);
    }
}

//! The records whose payload has a text, or has it not (`lacks`). The thread asking about a payload with "hold" in it waits
//! till the filter is opened, if it was made held
final class PayloadFilter : imported!"log_core.log_filter".LogFilter!wchar
{
    import std.typecons : Nullable;

    private wstring _text;
    private bool _lacks;
    private shared bool _open, _reached;

    this(wstring text, bool lacks = false, bool held = false) pure
    {
        _text = text;
        _lacks = lacks;
        _open = !held;
    }

    void open()
    {
        import core.atomic : atomicStore;

        atomicStore(_open, true);
    }

    //! A thread was held
    bool reached() const
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_reached);
    }

    bool matches(scope ref const(LogMessage!wchar) item) const
    {
        import core.atomic : atomicLoad, atomicStore;
        import std.algorithm.searching : canFind;
        import std.string : representation;
        import core.thread : Thread;
        import core.time : MonoTime, msecs;
        import utils.test_wait : testWaitLimit;

        const text = item.payloadText.representation;
        if (!atomicLoad(_open) && text.canFind("hold"w.representation))
        {
            atomicStore(*cast(shared(bool)*) &_reached, true);
            // A bounded wait that goes on: a throw in the thread of a pass ends the program, not the test
            const deadline = MonoTime.currTime + testWaitLimit;
            while (!atomicLoad(_open) && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
        }
        return text.canFind(_text.representation) != _lacks;
    }

    Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
        => matches(item) ? Nullable!uint(0) : Nullable!uint.init;

    bool needsPayload() const pure nothrow @nogc => true;

    immutable(imported!"log_core.log_filter".LogFilter!wchar) idup() const pure
        => cast(immutable) new PayloadFilter(_text, _lacks);

    imported!"log_core.log_filter".LogFilter!wchar dup() const pure => new PayloadFilter(_text, _lacks);
}

//! @returns a store of `lines` lines of `format`: the seconds from 1, the apps a0, a1, a2 by turns, the text "line <i>",
//!   " seven" after those divisible by 7
RecordStore storeOf(AppLines format, size_t lines)
{
    import std.array : appender;
    import std.format : formattedWrite;

    auto text = appender!string;
    foreach (i; 0 .. lines)
        text.formattedWrite("%s a%s line %s%s\n", i + 1, i % 3, i, i % 7 == 0 ? " seven" : "");
    return storeOf(new TestSource(text[]), format);
}

//! @returns a store of `lines` lines as storeOf(size_t) writes them, but those of a number ending in 3 unreadable
//!   (UnreadableLines): "unreadable <i>"
RecordStore unreadableStoreOf(size_t lines)
{
    import std.format : format;

    string text;
    foreach (i; 0 .. lines)
        text ~= i % 10 == 3 ? format!"unreadable %s\n"(i) : numberedLines(i, i + 1);
    return storeOf(new TestSource(text), new UnreadableLines());
}

//! @returns the lines `from` to `to` (excluded) as storeOf(size_t) writes them
string numberedLines(size_t from, size_t to)
{
    import std.array : appender;
    import std.format : formattedWrite;

    auto text = appender!string;
    foreach (i; from .. to)
        text.formattedWrite("line %s%s\n", i, i % 7 == 0 ? " seven" : "");
    return text[];
}

//! @brief Builds the time summary of the full blocks of the records of `store` it doesn't
//! cover, as the stage of the index does (domain/index/time_scan)
void summarizeTimes(RecordStore store)
{
    import domain.index.time_scan : foldTimeBlocks;
    import domain.index.time_summary : TimeBlock;

    const range = store.timesToBuild;
    if (range[0] < range[1])
        foldTimeBlocks(store.records, range[0], range[1], store.timeBlockLength, () => false,
            (ref const TimeBlock block) => store.appendTimeBlock(block));
}

//! A record of no time, in the lists of canLines
enum long noTime = long.min;

//! @returns lines of candump (formats/can/candump: a Time column of UTC) at the times
//!   `seconds`, "no time" lines for noTime
string canLines(const(double)[] seconds)
{
    import std.format : format;

    string text;
    foreach (t; seconds)
        text ~= t == noTime ? "no time\n" : format!"(%.6f) can0 123#00\n"(t);
    return text;
}

//! @returns a store of candump lines at the times `seconds` (canLines) over `source`,
//!   its time summary built of blocks of `blockLength` records
RecordStore canStore(TestSource source, size_t blockLength = 2)
{
    import formats.can.candump : CandumpFormat;

    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(blockLength));
    summarizeTimes(store);
    return store;
}

//! ditto, over a source of its own
RecordStore canStore(const(double)[] seconds, size_t blockLength = 2)
{
    return canStore(new TestSource(canLines(seconds)), blockLength);
}

//! @returns a store of `text` read by `format` over the ring of a stream: its head may be cut
//!   (RecordStore.trim)
RecordStore ringStore(string text, LogFormat format = null)
{
    auto ring = new RingMemory(text.length);
    ring.write(cast(const(ubyte)[]) text);
    return storeOf(ring, format);
}

//! @returns a store of candump lines at the times `seconds` (canLines) over the ring of a stream,
//!   its head cut (RecordStore.trim): the records before `first` are gone. Of no time summary, as
//!   any stream. The last record stays: `first` is below seconds.length
RecordStore trimmedCanStore(const(double)[] seconds, size_t first)
{
    import formats.can.candump : CandumpFormat;

    auto store = ringStore(canLines(seconds), new CandumpFormat());
    store.trim(store.records.offsetOf(first));
    assert(store.first == first && store.length == seconds.length);
    return store;
}

// A flag is no length: canStoreUnsummarized has no summary
@disable RecordStore canStore(const(double)[] seconds, bool summary);

//! @returns a store of candump lines at the times `seconds` (canLines) over `source`, of no
//!   time summary (one of no block at all: of no use from the first one)
RecordStore canStoreUnsummarized(TestSource source)
{
    import formats.can.candump : CandumpFormat;

    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(2, 0));
    summarizeTimes(store);
    return store;
}

//! ditto, over a source of its own
RecordStore canStoreUnsummarized(const(double)[] seconds)
{
    return canStoreUnsummarized(new TestSource(canLines(seconds)));
}

//! @brief Candump whose times, once armed, hold the thread reading them till it is opened: a pass that reads them
//! (the time summary, the sort of a pass of the order) is held so, and a cancel or a loss comes while it runs. Not the
//! thread that armed it (a document's: orderState reads the times after the time summary, TimeOrderReader)
import log_core.log_format : ColumnInfo, FormatInfo, ScanResult, TimedFormat;
import log_core.log_message : LogMessage;

final class GatedTimes : LogFormat, TimedFormat
{
    import formats.can.candump : CandumpFormat;
    import log_core.log_message : TimeKind;

    private CandumpFormat _candump;
    private shared bool _armed, _scanArmed, _reached, _open;
    private static bool armedHere; // thread-local, for every GatedTimes: a thread that armed one is never held
    static size_t timesReadHere; // thread-local: the times this thread read, of every GatedTimes

    this()
    {
        _candump = new CandumpFormat();
    }

    void arm()
    {
        import core.atomic : atomicStore;

        armedHere = true;
        atomicStore(_armed, true);
    }

    //! The records read from the file hold the thread too (a pass of the views over what the file got)
    void armScan()
    {
        import core.atomic : atomicStore;

        atomicStore(_scanArmed, true);
    }

    void open()
    {
        import core.atomic : atomicStore;

        atomicStore(_open, true);
    }

    bool reached() const
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_reached);
    }

    override FormatInfo info() const pure nothrow @nogc => _candump.info;
    override const(ColumnInfo)[] columns() const pure nothrow @nogc => _candump.columns;
    override ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        if (atomicLoad(_scanArmed))
            hold();
        return _candump.scanRecords(data, from, offsets, final_);
    }
    override const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc
        => _candump.recordAt(data, offset);
    override bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc
        => _candump.decode(msg, record);

    override bool timeOf(const(ubyte)[] data, size_t offset, out long ns, out TimeKind kind) const nothrow @nogc
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.thread : Thread;
        import core.time : msecs;

        ++timesReadHere;
        if (atomicLoad(_armed) && !armedHere)
            hold();
        return _candump.timeOf(data, offset, ns, kind);
    }

    // The thread here waits till the gate is opened
    private void hold() const nothrow @nogc
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.thread : Thread;
        import core.time : msecs;

        atomicStore(cast(shared) _reached, true);
        while (!atomicLoad(_open))
            Thread.sleep(1.msecs);
    }
}
