//! Measures what reading the time of every record costs in the load, which splits the file into records on one
//! thread through the window of LogIndex (domain/index/scan_window: blocks read into a buffer, not the mapping):
//! A, the time read in the load itself, from the bytes of the window just split (TimedFormat.timeOf, or the probes of
//! the short readers: they read the time only, the rest of a line unchecked), the blocks of the summary on the thread
//! of the load; B, the summary following the load in parts on the pool, through the mapping (Records.timeOf), as
//! LogIndex builds it; a pass of the summary of its own after the load (master before the summary in the load). A
//! DLT log (.dlt) or logcat threadtime (any other), the best of `rounds` (5); the file is read once before into the
//! page cache unless `cold` (one round, the cache as it is). "only <name>": the variant `name` alone, `rounds` times,
//! the cache as it is, to run each variant in a process of its own by turns on a file bigger than the cache leaves
//! room for (a round each: `<log> 1 only <name>`).
//! "profile <name>": the variant `name` in a loop, for a sampler (docs/experiments/2026-12-16-time-in-load.md).
//!
//! node scripts/build.mjs bench --bench load-times --against <rev> <log> [rounds] [cold | only <name> | profile <name>]
import core.memory : GC;
import core.time : MonoTime;
import std.conv : to;
import std.parallelism : TaskPool, totalCPUs;
import std.stdio : writefln;

import domain.index.record_store : Bunch, RecordStore;
import domain.index.scan_window : ScanWindow;
import domain.index.time_scan : foldTimeBlocks;
import domain.index.time_summary : TimeBlock, TimeSummaryOptions;
import formats.dlt.format : DltFormat;
import formats.logcat : LogcatFormat;
import log_core.byte_source : FileSource, ReadableSource;
import log_core.log_format : LogFormat;
import log_core.log_message : TimeKind;
import log_core.text.text_parsing : isValidDate, noYear, toEpochNs;

enum size_t followRecords = 16 * 16 * 1024; // LogIndex.followRecords

string kind;
string path;

LogFormat newFormat()
{
    return kind == "dlt" ? cast(LogFormat) new DltFormat(true) : new LogcatFormat(LogcatFormat.Variant.Threadtime);
}

// A store over the file opened anew, as a document opens it: a mapping of its own, no page of it touched yet
RecordStore newStore()
{
    return new RecordStore(new FileSource(path), newFormat(), TimeSummaryOptions.init);
}

// What a variant read: records with a time and the sum of their times, the same for all to be fair
struct Answer
{
    size_t timed;
    ulong sum;
    size_t records;
}

// The blocks of the summary as the load gives the times, a record at a time
struct Blocks
{
    RecordStore store;
    TimeBlock block;
    size_t inBlock;
    Answer* answer;

    void add(bool has, long ns)
    {
        if (has)
        {
            block.add(ns);
            ++answer.timed;
            answer.sum += ns;
        }
        if (++inBlock == store.timeBlockLength)
        {
            store.appendTimeBlock(block);
            block = TimeBlock.init;
            inBlock = 0;
        }
    }
}

// --- the short readers of the experiment ---

// DLT: the storage header of version 1 (seconds, microseconds), the message of version 1; else none (left to
// the full reader in a real one: the answer tells whether any record of the log took that way)
bool fastDltTime(const(ubyte)[] data, size_t offset, out long ns) pure nothrow @nogc
{
    if (offset + 17 > data.length)
        return false;
    const p = data.ptr + offset;
    if (p[0] != 'D' || p[1] != 'L' || p[2] != 'T' || p[3] != 1 || ((p[16] >> 5) & 7) == 2)
        return false;
    const seconds = p[4] | (p[5] << 8) | (p[6] << 16) | (cast(uint) p[7] << 24);
    const micros = p[8] | (p[9] << 8) | (p[10] << 16) | (cast(uint) p[11] << 24);
    ns = seconds * 1_000_000_000L + micros * 1000L;
    return true;
}

// logcat threadtime: "MM-DD HH:MM:SS.mmm" at fixed places, the day's start kept while the day stays
struct LogcatTimes
{
    uint lastMonthDay = uint.max;
    long dayStart;

    static bool digits(const(char)* p, size_t n, out uint value) pure nothrow @nogc
    {
        uint v = 0;
        foreach (i; 0 .. n)
        {
            const d = cast(uint)(p[i] - '0');
            if (d > 9)
                return false;
            v = v * 10 + d;
        }
        value = v;
        return true;
    }

    bool timeOf(const(ubyte)[] data, size_t offset, out long ns) nothrow @nogc
    {
        if (offset + 19 > data.length)
            return false;
        const p = cast(const(char)*)(data.ptr + offset);
        if (p[2] != '-' || p[5] != ' ' || p[8] != ':' || p[11] != ':' || p[14] != '.' || p[18] != ' ')
            return false;
        uint month, day, h, m, s, ms;
        if (!digits(p, 2, month) || !digits(p + 3, 2, day) || !digits(p + 6, 2, h) || !digits(p + 9, 2, m)
            || !digits(p + 12, 2, s) || !digits(p + 15, 3, ms) || h > 23 || m > 59 || s > 60)
            return false;
        const monthDay = month * 100 + day;
        if (monthDay != lastMonthDay)
        {
            if (!isValidDate(noYear, month, day))
                return false;
            dayStart = toEpochNs(noYear, month, day, 0);
            lastMonthDay = monthDay;
        }
        ns = dayStart + ((h * 60L + m) * 60 + s) * 1_000_000_000L + ms * 1_000_000L;
        return true;
    }
}

// --- the load ---

// The window of the stand: ScanWindow's way (blocks of 4 MB read after the place of the scan, the tail of a record
// carried, a lead kept before it), but its bytes and their place in the file are there to read: variant A reads the
// times in them. No limit of the window: the records of the logs measured are short
struct Window
{
    enum size_t block = ScanWindow.defaultBlock, ahead = ScanWindow.defaultAhead, lead = ScanWindow.lead;

    ReadableSource source;
    ubyte[] buffer;
    size_t base, have;

    const(ubyte)[] bytes() const return => buffer[0 .. have];

    // The records after what `store` scanned, the window read further when too few bytes are left in it
    Bunch findRecords(RecordStore store, size_t tail)
    {
        import core.stdc.string : memmove;

        const from = store.scannedBytes;
        bool more = false;
        for (;;)
        {
            const kept = from < lead ? from : lead;
            if (from < base || from > base + have)
            {
                base = from - kept;
                have = 0;
            }
            bool reaches = base + have >= tail;
            if (!reaches && (more || base + have - from < ahead))
            {
                if (from - base > kept)
                {
                    const gone = from - base - kept;
                    memmove(buffer.ptr, buffer.ptr + gone, have - gone);
                    have -= gone;
                    base += gone;
                }
                const want = block < tail - (base + have) ? block : tail - (base + have);
                if (buffer.length < have + want)
                    buffer.length = (have + want) * 2;
                size_t got = 0;
                while (got < want)
                {
                    const n = source.readAt(base + have + got, buffer[have + got .. have + want]);
                    if (n == 0)
                        break;
                    got += n;
                }
                have += got;
                reaches = base + have >= tail;
            }
            auto bunch = store.findRecords(buffer[0 .. have], base, reaches);
            if (reaches || bunch.found.count > 0 || bunch.found.next != from || bunch.end)
                return bunch;
            more = true;
        }
    }
}

enum Load
{
    mapped, // RecordStore.findRecords over the mapping: the load before read-window
    window, // ScanWindow, as LogIndex.scanOffsets
    copy, // the Window of the stand
}

// The next bunch of records of `store`, appended: false at the end of the file. `before`: the records of the store
// before it; `offsets`: where in the file its records start (Bunch.records)
bool nextBunch(RecordStore store, Load load, ref ScanWindow scan, ref Window window, out size_t before,
    out const(size_t)[] offsets, ref Bunch bunch)
{
    const tail = store.data.length;
    final switch (load)
    {
    case Load.mapped:
        bunch = store.findRecords(store.data, true);
        break;
    case Load.window:
        bunch = scan.findRecords(store, tail, true);
        break;
    case Load.copy:
        bunch = window.findRecords(store, tail);
        break;
    }
    if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
        return false;
    before = store.length;
    store.append(bunch);
    offsets = bunch.records;
    return true;
}

// The loads of a store, one a variant
struct Loader
{
    RecordStore store;
    Load load;
    ScanWindow scan;
    Window window;
    Bunch bunch;
    size_t before;
    const(size_t)[] offsets;

    this(RecordStore store, Load load)
    {
        this.store = store;
        this.load = load;
        scan = ScanWindow(store.readableSource, ScanWindow.defaultBlock);
        window.source = store.readableSource;
    }

    @disable this(this);

    bool next() => nextBunch(store, load, scan, window, before, offsets, bunch);
}

// --- the variants ---

Answer loadOnly(RecordStore store, Load load)
{
    auto loader = Loader(store, load);
    while (loader.next())
    {
    }
    return Answer(0, 0, store.length);
}

// The reader of before the summary in the load (Records.timeOf: through the mapping) on the records just appended
Answer inLoadRecords(RecordStore store, Load load)
{
    Answer answer;
    auto blocks = Blocks(store, TimeBlock.init, 0, &answer);
    auto loader = Loader(store, load);
    while (loader.next())
    {
        const records = store.records;
        foreach (r; loader.before .. store.length)
        {
            long ns;
            const has = records.timeOf(r, ns);
            blocks.add(has, ns);
        }
    }
    answer.records = store.length;
    return answer;
}

// A: the time of each record from the bytes of the window it was just split from, by `read` (offset in them)
Answer inLoadWindow(RecordStore store, scope bool delegate(const(ubyte)[] bytes, size_t at, out long ns) read)
{
    Answer answer;
    auto blocks = Blocks(store, TimeBlock.init, 0, &answer);
    auto loader = Loader(store, Load.copy);
    while (loader.next())
    {
        const bytes = loader.window.bytes;
        const base = loader.window.base;
        foreach (offset; loader.offsets)
        {
            long ns;
            const has = read(bytes, offset - base, ns);
            blocks.add(has, ns);
        }
    }
    answer.records = store.length;
    return answer;
}

// A by the format (TimedFormat.timeOf: the readers of the formats as they are)
Answer inLoadFormat(RecordStore store)
{
    import log_core.log_format : TimedFormat;

    const timed = cast(const TimedFormat) store.format;
    return inLoadWindow(store, (const(ubyte)[] bytes, size_t at, out long ns) {
        TimeKind kind;
        return timed.timeOf(bytes, at, ns, kind) && ns != 0;
    });
}

// A by the probes of the short readers
Answer inLoadShort(RecordStore store)
{
    LogcatTimes logcat;
    const dlt = kind == "dlt";
    return inLoadWindow(store, (const(ubyte)[] bytes, size_t at, out long ns)
        => dlt ? fastDltTime(bytes, at, ns) : logcat.timeOf(bytes, at, ns));
}

Answer summaryOf(RecordStore store, TaskPool pool)
{
    Answer answer;
    const range = store.timesToBuild;
    foldTimeBlocks(store.records, range[0], range[1], store.timeBlockLength, () => false,
        (ref const TimeBlock block) {
            answer.timed += block.timed;
            return store.appendTimeBlock(block);
        }, pool);
    return answer;
}

// The summary following the load: parts of followRecords, after each the full blocks of it on the pool
Answer follower(RecordStore store, TaskPool pool)
{
    Answer answer;
    auto loader = Loader(store, Load.window);
    size_t partStart = 0;
    for (;;)
    {
        const more = loader.next();
        if (!more || store.length - partStart >= followRecords)
        {
            answer.timed += summaryOf(store, pool).timed;
            partStart = store.length;
        }
        if (!more)
            break;
    }
    answer.records = store.length;
    return answer;
}

void main(string[] args)
{
    import std.algorithm : endsWith;

    kind = args[1].endsWith(".dlt") ? "dlt" : "logcat";
    path = args[1];
    const cold = args.length > 3 && args[3] == "cold";
    const rounds = cold ? 1 : args.length > 2 ? args[2].to!size_t : 5;
    auto pool = new TaskPool(totalCPUs - 1);
    scope (exit)
        pool.finish(true);

    Answer delegate(RecordStore)[string] variants = [
        "load, mapped": (s) => loadOnly(s, Load.mapped),
        "load": (s) => loadOnly(s, Load.window),
        "load, the window of the stand": (s) => loadOnly(s, Load.copy),
        "load + Records.timeOf": (s) => inLoadRecords(s, Load.window),
        "A: load + format timeOf in the window": (s) => inLoadFormat(s),
        "A: load + short probe in the window": (s) => inLoadShort(s),
        "B: load, summary follows": (s) => follower(s, pool),
        "load, then summary": (s) { loadOnly(s, Load.window); return summaryOf(s, pool); },
    ];
    const order = ["load, mapped", "load", "load, the window of the stand", "load + Records.timeOf",
        "A: load + format timeOf in the window", "A: load + short probe in the window", "B: load, summary follows",
        "load, then summary"];

    if (args.length > 4 && args[3] == "profile")
    {
        foreach (_; 0 .. rounds)
            variants[args[4]](newStore());
        return;
    }

    void measure(string name)
    {
        long best = long.max;
        Answer answer;
        foreach (_; 0 .. rounds)
        {
            auto store = newStore();
            GC.collect();
            const at = MonoTime.currTime;
            answer = variants[name](store);
            const us = (MonoTime.currTime - at).total!"usecs";
            store.release(); // its mapping goes
            if (us < best)
                best = us;
        }
        writefln("%s: %.1f ms (%s records, %s timed%s)", name, best / 1000.0, answer.records, answer.timed,
            answer.sum ? ", sum " ~ answer.sum.to!string : "");
    }

    if (args.length > 4 && args[3] == "only") // one variant, one round, the cache as it is: a process a variant
    {
        measure(args[4]);
        return;
    }
    if (!cold)
        loadOnly(newStore(), Load.window); // the file into the page cache
    foreach (name; order)
        measure(name);
    // The pass of the summary alone, on a store loaded (from the cache unless cold: then read anew from the disk)
    long least = long.max;
    Answer answer;
    foreach (r; 0 .. rounds)
    {
        auto store = newStore();
        loadOnly(store, Load.window);
        GC.collect();
        const at = MonoTime.currTime;
        answer = summaryOf(store, pool);
        const us = (MonoTime.currTime - at).total!"usecs";
        store.release();
        if (us < least)
            least = us;
    }
    writefln("summary pass alone: %.1f ms (%s timed, %s threads)", least / 1000.0, answer.timed, totalCPUs - 1);
}
