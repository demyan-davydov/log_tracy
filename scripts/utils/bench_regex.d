//! Measures the regex engine of `utils/text_regex` alone, on records in memory: `TextRegex.foundIn`
//! and `RegexSet.foundIn` on blocks of 8192 records in a task pool, 1 and 8 threads, with no
//! file, no format and no index around. It uses only the API of `text_regex` that every
//! engine of it keeps, so one file measures any version of that module: compile it with
//! the module of each side (`master` and the working tree) and compare.
//!
//! ldc2 -O3 -release -enable-inlining -preview=in -preview=dip1000 -preview=dtorfields -Iutils/source \
//!     scripts/utils/bench_regex.d utils/source/utils/text_regex.d -of=/tmp/bench_regex   (+ the pcre2 package)
//! /tmp/bench_regex [records (200000)] [rounds (5)] [texts.txt]
//!
//! Records are `svc<N>: ` and 8-16 words of a small dictionary (seed 1); a second set has `ж ` before
//! each, a text that is not ASCII. With `texts.txt` (a line a record, `dump_texts` writes one from a
//! log) the records are those lines, repeated up to the count, in place of the synthetic ones. A measure is the best of the rounds, in ms (`bench.mjs` reads such
//! lines), with how many records matched: the same count in every version means the same answers.
module bench_regex;

import core.time : MonoTime;
import std.array : appender;
import std.conv : to;
import std.parallelism : TaskPool;
import std.range : chunks;
import std.stdio : writefln;

import utils.text_regex : RegexSet, TextRegex;

immutable string[] dictionary = [
    "ERROR", "WARN", "INFO", "id=42", "id=7", "failed", "connection", "timeout", "value=3.14", "retry",
    "started", "stopped", "request", "response", "closed", "opened", "queued", "dropped", "accepted", "refused",
];

//! The lines of `path` as records, repeated up to `count`; `nonAscii`: `ж ` before each
wstring[] recordsOf(string path, size_t count, bool nonAscii)
{
    import std.file : readText;
    import std.string : splitLines;

    const lines = readText(path).splitLines;
    auto records = new wstring[count];
    foreach (i, ref record; records)
        record = (nonAscii ? "ж "w : ""w) ~ lines[i % lines.length].to!wstring;
    return records;
}

wstring[] makeRecords(size_t count, bool nonAscii)
{
    ulong state = 1;
    size_t next(size_t bound)
    {
        state = state * 6364136223846793005UL + 1442695040888963407UL;
        return cast(size_t)((state >> 33) % bound);
    }

    auto records = new wstring[count];
    foreach (i, ref record; records)
    {
        auto text = appender!wstring;
        if (nonAscii)
            text ~= "ж "w;
        text ~= ("svc" ~ next(50).to!string ~ ": ").to!wstring;
        foreach (_; 0 .. 8 + next(9))
        {
            text ~= dictionary[next(dictionary.length)].to!wstring;
            text ~= ' ';
        }
        record = text[].idup;
    }
    return records;
}

//! @return how many of `records` `matches` accepts, in blocks over `threads` workers
size_t scan(alias matches)(const wstring[] records, size_t threads)
{
    import core.atomic : atomicOp;

    shared size_t total;
    auto pool = new TaskPool(threads - 1);
    scope (exit)
        pool.finish(true);
    foreach (block; pool.parallel(records.chunks(8192), 1))
    {
        size_t mine;
        foreach (record; block)
            if (matches(record))
                ++mine;
        atomicOp!"+="(total, mine);
    }
    return total;
}

void measure(alias matches)(string name, const wstring[] records, size_t threads, size_t rounds)
{
    double best = double.infinity;
    size_t count;
    foreach (_; 0 .. rounds)
    {
        const start = MonoTime.currTime;
        count = scan!matches(records, threads);
        const ms = (MonoTime.currTime - start).total!"usecs" / 1000.0;
        if (ms < best)
            best = ms;
    }
    writefln!"%s, %s thread%s: %.1f ms (%s of %s)"(name, threads, threads == 1 ? "" : "s", best, count, records.length);
}

void main(string[] args)
{
    const count = args.length > 1 ? args[1].to!size_t : 200_000;
    const rounds = args.length > 2 ? args[2].to!size_t : 5;
    const texts = args.length > 3 ? args[3] : null;
    const names = ["ascii", "not ascii"];
    const sets = [texts is null ? makeRecords(count, false) : recordsOf(texts, count, false),
        texts is null ? makeRecords(count, true) : recordsOf(texts, count, true)];

    static immutable patterns = [
        `\bERROR\b`, `\bid=\d+`, `\b\w+ed\b`, `^(svc1|\[D\])`, `connection.*timeout`, `(?=.*retry)(?!.*closed)failed`,
    ];
    foreach (n, ref set; sets)
    {
        const name = names[n];
        foreach (pattern; patterns)
        {
            const re = TextRegex(pattern.to!wstring, false);
            foreach (threads; [1, 8])
                measure!(text => re.foundIn(text))(name ~ " " ~ pattern, set, threads, rounds);
        }
        const nocase = TextRegex(`timeout.*FAILED`w, true);
        foreach (threads; [1, 8])
            measure!(text => nocase.foundIn(text))(name ~ " ignore case", set, threads, rounds);
        // more expressions than any cache of a thread keeps, tried by turns on each record
        TextRegex[] twelve;
        foreach (word; ["zzzA", "zzzB", "zzzC", "zzzD", "zzzE", "zzzF", "zzzG", "zzzH", "zzzI", "zzzJ", "zzzK", "refused"])
            twelve ~= TextRegex(word.to!wstring, false);
        foreach (threads; [1, 8])
            measure!((text) { foreach (ref one; twelve) if (one.foundIn(text)) return true; return false; })(
                name ~ " twelve by turns", set, threads, rounds);
        // two expressions on each record: the case `std.regex` made worse with more threads
        const two = RegexSet([TextRegex(`id=7\b`w, false), TextRegex(`refused.*dropped`w, true)]);
        const apart = [TextRegex(`id=7\b`w, false), TextRegex(`refused.*dropped`w, true)];
        foreach (threads; [1, 8])
        {
            measure!(text => two.foundIn(text))(name ~ " set of two", set, threads, rounds);
            measure!((text) { foreach (ref one; apart) if (one.foundIn(text)) return true; return false; })(
                name ~ " two by turns", set, threads, rounds);
        }
    }
}
