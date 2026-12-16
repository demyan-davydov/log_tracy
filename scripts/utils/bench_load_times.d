//! Measures what reading the time of every record costs in the load (RecordStore.findRecords and append on one
//! thread), by Records.timeOf, by TimedFormat.timeOf alone and by the short readers of the experiment (their probes
//! here: they read the time only, the remaining lines of the format unchecked), against a pass of the time summary of
//! its own after the load and a summary that follows the load in parts on the pool, as LogIndex builds it
//! (docs/experiments/2026-12-16-time-in-load.md). A DLT log (.dlt) or logcat threadtime (any other), the best of
//! `rounds` (5), the file read once before into the page cache; "profile": the format's timeOf only, for a sampler.
//!
//! node scripts/build.mjs bench --bench load-times --against <rev> <log> [rounds] [profile]
import core.memory : GC;
import core.time : MonoTime;
import std.conv : to;
import std.parallelism : TaskPool, totalCPUs;
import std.stdio : writefln;

import domain.index.record_store : Bunch, RecordStore;
import domain.index.time_scan : foldTimeBlocks;
import domain.index.time_summary : TimeBlock, TimeSummaryOptions;
import formats.dlt.format : DltFormat;
import formats.logcat : LogcatFormat;
import log_core.byte_source : FileSource;
import log_core.log_format : LogFormat;
import log_core.log_message : TimeKind;
import log_core.text.text_parsing : isValidDate, noYear, toEpochNs;

enum size_t followRecords = 16 * 16 * 1024; // LogIndex.followRecords

string kind;
FileSource source;

LogFormat newFormat()
{
    return kind == "dlt" ? cast(LogFormat) new DltFormat(true) : new LogcatFormat(LogcatFormat.Variant.Threadtime);
}

RecordStore newStore()
{
    return new RecordStore(source, newFormat(), TimeSummaryOptions.init);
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
        if (++inBlock == 4096)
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

// --- the variants ---

bool nextBunch(RecordStore store, out size_t before, out const(size_t)[] offsets, ref Bunch bunch)
{
    bunch = store.findRecords(store.data, true);
    if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
        return false;
    before = store.length;
    store.append(bunch);
    offsets = bunch.records;
    return true;
}

Answer loadOnly(RecordStore store)
{
    Bunch bunch;
    size_t before;
    const(size_t)[] offsets;
    while (nextBunch(store, before, offsets, bunch))
    {
    }
    return Answer(0, 0, store.length);
}

// The reader of today (Records.timeOf: TimedFormat.timeOf through the format) on the records just appended
Answer inLoadToday(RecordStore store)
{
    Answer answer;
    auto blocks = Blocks(store, TimeBlock.init, 0, &answer);
    Bunch bunch;
    size_t before;
    const(size_t)[] offsets;
    while (nextBunch(store, before, offsets, bunch))
    {
        const records = store.records;
        foreach (r; before .. store.length)
        {
            long ns;
            const has = records.timeOf(r, ns);
            blocks.add(has, ns);
        }
    }
    answer.records = store.length;
    return answer;
}

// A short reader on the offsets the scan found, the bytes just read (as RecordStore.findRecords reads the marks)
Answer inLoadShort(RecordStore store)
{
    Answer answer;
    auto blocks = Blocks(store, TimeBlock.init, 0, &answer);
    LogcatTimes logcat;
    const dlt = kind == "dlt";
    Bunch bunch;
    size_t before;
    const(size_t)[] offsets;
    while (nextBunch(store, before, offsets, bunch))
    {
        const data = store.data;
        foreach (offset; offsets)
        {
            long ns;
            const has = dlt ? fastDltTime(data, offset, ns) : logcat.timeOf(data, offset, ns);
            blocks.add(has, ns);
        }
    }
    answer.records = store.length;
    return answer;
}

// The format's reader of today (TimedFormat.timeOf) on the offsets the scan found: without Records.timeOf around it
Answer inLoadFormat(RecordStore store)
{
    import log_core.log_format : TimedFormat;

    Answer answer;
    auto blocks = Blocks(store, TimeBlock.init, 0, &answer);
    const timed = cast(const TimedFormat) store.format;
    Bunch bunch;
    size_t before;
    const(size_t)[] offsets;
    while (nextBunch(store, before, offsets, bunch))
    {
        const data = store.data;
        foreach (offset; offsets)
        {
            long ns;
            TimeKind kind;
            const has = timed.timeOf(data, offset, ns, kind) && ns != 0;
            blocks.add(has, ns);
        }
    }
    answer.records = store.length;
    return answer;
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
    Bunch bunch;
    size_t before;
    const(size_t)[] offsets;
    size_t partStart = 0;
    for (;;)
    {
        const more = nextBunch(store, before, offsets, bunch);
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
    source = new FileSource(args[1]);
    const rounds = args.length > 2 ? args[2].to!size_t : 5;
    auto pool = new TaskPool(totalCPUs - 1);
    scope (exit)
        pool.finish(true);

    long[string] best;
    string[string] answers;
    void measure(string name, scope Answer delegate(RecordStore) run)
    {
        foreach (_; 0 .. rounds)
        {
            auto store = newStore();
            GC.collect();
            const at = MonoTime.currTime;
            const answer = run(store);
            const us = (MonoTime.currTime - at).total!"usecs";
            if (name !in best || us < best[name])
                best[name] = us;
            answers[name] = answer.records.to!string ~ " records, " ~ answer.timed.to!string ~ " timed"
                ~ (answer.sum ? ", sum " ~ answer.sum.to!string : "");
        }
        writefln("%s: %.1f ms (%s)", name, best[name] / 1000.0, answers[name]);
    }

    if (args.length > 3 && args[3] == "profile")
    {
        foreach (_; 0 .. rounds)
            inLoadFormat(newStore());
        return;
    }
    loadOnly(newStore()); // the file into the page cache
    measure("load", (s) => loadOnly(s));
    measure("load + time today", (s) => inLoadToday(s));
    measure("load + format timeOf", (s) => inLoadFormat(s));
    measure("load + short reader", (s) => inLoadShort(s));
    measure("load, then summary", (s) { loadOnly(s); return summaryOf(s, pool); });
    measure("load, summary follows", (s) => follower(s, pool));
    // the pass of the summary alone, on a store loaded
    foreach (_; 0 .. 1)
    {
        long least = long.max;
        Answer answer;
        foreach (r; 0 .. rounds)
        {
            auto store = newStore();
            loadOnly(store);
            GC.collect();
            const at = MonoTime.currTime;
            answer = summaryOf(store, pool);
            const us = (MonoTime.currTime - at).total!"usecs";
            if (us < least)
                least = us;
        }
        writefln("summary pass alone: %.1f ms (%s timed, %s threads)", least / 1000.0, answer.timed, totalCPUs - 1);
    }
}
