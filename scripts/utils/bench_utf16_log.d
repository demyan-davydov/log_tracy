//! Measures what a text log in UTF-16 costs beside the same log in UTF-8: its records found, their times read, their decoding.
//! logcat lines made here, of 90 characters and of 32 000 (in UTF-16 a record is cut at 21 845: two records), the messages
//! in ASCII or in Cyrillic; ms a log, the best of 5. Results: docs/experiments/2026-12-17-utf16-to-utf8.md.
//!
//! ldc2 -O3 -release -boundscheck=off -enable-inlining -i -preview=in -preview=dip1000 -preview=dtorfields -Iengine/source \
//!     -Iutils/source scripts/utils/bench_utf16_log.d -of=build/tools/bench_utf16_log && build/tools/bench_utf16_log
//! (against another version of utils/utf: a copy of utils/source with it in place of -Iutils/source)
import formats.logcat : LogcatFormat;
import log_core.log_format : LogFormat, ScanTimedFormat;
import log_core.log_message : LogMessage, TimeKind;
import log_core.text.text_format : inEncoding;
import log_core.text_encoding : TextEncoding;
import std.conv : to;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.exception : enforce;
import std.stdio : writefln;

// A log of `lines` lines of about `units` characters, different ones
string logOf(size_t lines, size_t units, const string[] words)
{
    import std.array : appender;
    import std.format : formattedWrite;
    import std.random : Random, uniform;
    import std.utf : codeLength;

    auto random = Random(1);
    auto log = appender!string;
    foreach (k; 0 .. lines)
    {
        log.formattedWrite!"12-17 10:%02d:%02d.%03d  1234  5678 I Conn    : "(k / 60_000 % 60, k / 1000 % 60, k % 1000);
        for (size_t length = 47; length < units;)
        {
            const word = uniform(0, 5, random) == 0 ? uniform(0, 100_000, random).to!string : words[uniform(0, $, random)];
            log ~= word;
            log ~= ' ';
            length += codeLength!wchar(word) + 1;
        }
        log ~= '\n';
    }
    return log[];
}

void measure(string name, const LogFormat format, const(ubyte)[] data)
{
    import std.algorithm : min;

    double[3] best = double.max; // the records found, their times, their decoding
    auto offsets = new size_t[200_000];
    size_t records;
    const timed = cast(const ScanTimedFormat) format;
    foreach (_; 0 .. 5)
    {
        auto watch = StopWatch(AutoStart.yes);
        void took(size_t step)
        {
            best[step] = min(best[step], watch.peek.total!"usecs" / 1000.0);
            watch.reset;
        }

        records = 0;
        for (size_t at = 0; at < data.length;)
        {
            const found = format.scanRecords(data, at, offsets[records .. $], true);
            enforce(found.count > 0, "no room for the offsets");
            records += found.count;
            at = found.next;
        }
        took(0);
        size_t withTime;
        long ns;
        TimeKind kind;
        foreach (offset; offsets[0 .. records])
            withTime += timed.timeOf(data, offset, ns, kind);
        took(1);
        size_t decoded;
        LogMessage!wchar message;
        foreach (offset; offsets[0 .. records])
            decoded += format.decode(message, format.recordAt(data, offset));
        took(2);
        enforce(withTime > 0 && decoded == records, "records not read");
    }
    writefln("%-32s %6s records, %4.0f MB: found %6.1f ms, times %6.1f ms, decoded %6.1f ms", name, records,
        data.length / 1048576.0, best[0], best[1], best[2]);
}

void main()
{
    const latin = ["connected", "id=", "to", "10.0.0.5:443", "after", "retries", "socket", "timeout"];
    const cyrillic = ["ошибка", "соединения", "с", "сервером:", "таймаут,", "повтор", "из", "😀"];
    auto format = new LogcatFormat(LogcatFormat.Variant.Threadtime);
    foreach (inCyrillic; [false, true])
        foreach (size_t[2] size; [[65_536, 90], [4096, 32_000]])
        {
            const log = logOf(size[0], size[1], inCyrillic ? cyrillic : latin);
            const name = size[1].to!string ~ " characters, " ~ (inCyrillic ? "cyrillic" : "ascii");
            measure(name ~ ", UTF-8", format, cast(const(ubyte)[]) log);
            measure(name ~ ", UTF-16", inEncoding(format, TextEncoding.utf16le), cast(const(ubyte)[]) log.to!wstring);
        }
}
