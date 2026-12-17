//! Measures UTF-16 to UTF-8 (docs/experiments/2026-12-17-utf16-to-utf8.md): std.utf.toUTF8, the loop that
//! appends a character at a time with std.utf.encode (log_algebra/cells.utf8Of before utils/utf16), and
//! utils/utf16 (utf8Of: one allocation of the exact length; writeUtf8 into a buffer, no allocation), each on one
//! text a million times; an ASCII line of a log and one of Cyrillic and an emoji. The answers are checked equal.
//!
//! ldc2 -O3 -release -preview=in -preview=dip1000 -preview=dtorfields -Isource scripts/utils/bench_utf16.d \
//!     source/utils/utf16.d -of=build/tools/bench_utf16 && build/tools/bench_utf16
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.stdio : writefln;
import utils.utf16 : utf8Of, writeUtf8;

// The loop of log_algebra/cells.utf8Of before utils/utf16
string appendedOf(scope const(wchar)[] text) pure nothrow @safe
{
    import std.typecons : Yes;
    import std.utf : encode, replacementDchar;

    char[] utf8;
    utf8.reserve(text.length);
    for (size_t i = 0; i < text.length; ++i)
    {
        const unit = text[i];
        dchar c = unit;
        if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < text.length && text[i + 1] >= 0xDC00 && text[i + 1] <= 0xDFFF)
            c = 0x10000 + ((unit - 0xD800) << 10) + (text[++i] - 0xDC00);
        else if (unit >= 0xD800 && unit <= 0xDFFF)
            c = replacementDchar;
        char[4] buffer;
        utf8 ~= buffer[0 .. encode!(Yes.useReplacementDchar)(buffer, c)];
    }
    return (() @trusted => cast(string) utf8)();
}

void main()
{
    import std.utf : toUTF8;

    enum times = 1_000_000;
    const wstring[2] texts = ["2026-12-17 10:20:30.123 INFO  [conn] connected id=48716 to 10.0.0.5:443 after 3 retries"w,
        "Ошибка соединения с сервером: таймаут 30 с, повтор 3 из 5 😀 id=48716"w];
    foreach (k, text; texts)
    {
        assert(utf8Of(text) == text.toUTF8 && appendedOf(text) == text.toUTF8);
        size_t sink;
        auto watch = StopWatch(AutoStart.yes);
        foreach (_; 0 .. times)
            sink += text.toUTF8.length;
        const std_ = watch.peek.total!"msecs";
        watch.reset;
        foreach (_; 0 .. times)
            sink += appendedOf(text).length;
        const appended = watch.peek.total!"msecs";
        watch.reset;
        foreach (_; 0 .. times)
            sink += utf8Of(text).length;
        const exact = watch.peek.total!"msecs";
        watch.reset;
        char[512] buffer;
        foreach (_; 0 .. times)
            sink += writeUtf8(text, buffer[]);
        const nogc = watch.peek.total!"msecs";
        writefln("%s: toUTF8 %s ms, appended %s ms, utf8Of %s ms, writeUtf8 %s ms (%s)", k ? "cyrillic+emoji" : "ascii",
            std_, appended, exact, nogc, sink % 7);
    }
}
