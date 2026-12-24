//! Measures the conversions of utils/utf, each on one text a million times; the answers are checked equal.
//! UTF-16 to UTF-8 (docs/experiments/2026-12-17-utf16-to-utf8.md): std.utf.toUTF8, the loop that appends a
//! character at a time with std.utf.encode (log_algebra/cells.utf8Of before utils/utf16), utf8Of (one
//! allocation of the exact length), writeUtf8 into a buffer; an ASCII line of a log, one of Cyrillic and an emoji.
//! UTF-8 to UTF-16 (docs/experiments/2026-12-17-utf8-to-utf16.md): std.utf.toUTF16, the loop of
//! LogMessage.copyUtf8to before utils/utf, writeUtf16 into a buffer; the same lines and one with bad bytes.
//! UTF-16 to UTF-8 as a log is read (benchLines): 4096 different lines of a kind, by units and by the bytes of a file in
//! either order (Utf16Bytes, what the text formats read a log in UTF-16 by), into a buffer with room for any text and
//! into one of the exact length; ns a line, the best of 5. The one text a million times tells less: the processor
//! learns its branches, and the same loop took 35 or 70 ns by where it was called from.
//! A whole log in UTF-16: bench_utf16_log.d.
//!
//! ldc2 -O3 -release -boundscheck=off -preview=in -preview=dip1000 -preview=dtorfields -Iutils/source scripts/utils/bench_utf.d \
//!     utils/source/utils/utf.d -of=build/tools/bench_utf && build/tools/bench_utf
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.stdio : writefln;
import utils.utf : ByteOrder, Utf16Bytes, utf8Of, writeUtf16, writeUtf8;

// The loop of log_algebra/cells.utf8Of before utils/utf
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

// The loop of LogMessage.copyUtf8to (wchar) before utils/utf: a bad byte '?', a continuation byte not checked
wchar[] copyUtf8toBefore(const(char)[] utf8, wchar[] dst) pure nothrow @nogc
{
    size_t i = 0;
    while (i < utf8.length && dst.length > 0)
    {
        dchar cp;
        ubyte b0 = cast(ubyte) utf8[i];
        if (b0 < 0x80)
        {
            cp = b0;
            i += 1;
        }
        else if ((b0 & 0xE0) == 0xC0 && i + 1 < utf8.length)
        {
            cp = ((b0 & 0x1F) << 6) | (cast(ubyte) utf8[i + 1] & 0x3F);
            i += 2;
        }
        else if ((b0 & 0xF0) == 0xE0 && i + 2 < utf8.length)
        {
            cp = ((b0 & 0x0F) << 12) | ((cast(ubyte) utf8[i + 1] & 0x3F) << 6) | (cast(ubyte) utf8[i + 2] & 0x3F);
            i += 3;
        }
        else if ((b0 & 0xF8) == 0xF0 && i + 3 < utf8.length)
        {
            cp = ((b0 & 0x07) << 18) | ((cast(ubyte) utf8[i + 1] & 0x3F) << 12)
                | ((cast(ubyte) utf8[i + 2] & 0x3F) << 6) | (cast(ubyte) utf8[i + 3] & 0x3F);
            i += 4;
        }
        else
        {
            cp = '?';
            i += 1;
        }
        if (cp <= 0xFFFF)
        {
            dst[0] = cast(wchar) cp;
            dst = dst[1 .. $];
        }
        else if (cp <= 0x10FFFF)
        {
            if (dst.length < 2)
                break;
            dst[0] = cast(wchar)(((cp - 0x10000) >> 10) + 0xD800);
            dst[1] = cast(wchar)(((cp - 0x10000) & 0x3FF) + 0xDC00);
            dst = dst[2 .. $];
        }
    }
    return dst;
}

// The bytes of `text` in UTF-16 of `order`
const(ubyte)[] bytesOf(ByteOrder order)(wstring text)
{
    ubyte[] bytes;
    foreach (wchar c; text)
        bytes ~= order == ByteOrder.big ? [cast(ubyte)(c >> 8), cast(ubyte) c] : [cast(ubyte) c, cast(ubyte)(c >> 8)];
    return bytes;
}

// ns a text to write `texts` (wstring or Utf16Bytes) in UTF-8, the best of 5, each checked first (enforce: -release
// drops an assert). exact: into a buffer of the length of its UTF-8, the room checked at the end; else room for any
double nsEach(Units)(Units[] texts, string[] expected, bool exact)
{
    import std.algorithm : map, maxElement, min, sum;
    import std.exception : enforce;

    auto buffer = new char[3 * texts.map!(t => t.length).maxElement + 1];
    foreach (k, text; texts)
        enforce(buffer[0 .. writeUtf8(text, buffer).written] == expected[k], "written wrong: " ~ expected[k]);
    const rounds = 1 + 40_000_000 / (texts.length * texts[0].length);
    double best = double.max;
    foreach (_; 0 .. 5)
    {
        size_t written;
        auto watch = StopWatch(AutoStart.yes);
        foreach (round; 0 .. rounds)
            foreach (k, text; texts)
                written += writeUtf8(text, exact ? buffer[0 .. expected[k].length] : buffer).written;
        const ns = watch.peek.total!"nsecs";
        // (the sum read: no work of the loop may be dropped)
        enforce(written == rounds * expected.map!(e => e.length).sum, "written not whole");
        best = min(best, ns / cast(double)(rounds * texts.length));
    }
    return best;
}

// Lines of a log of `units` units or a little more: a head of ASCII or none, then words of `words` and numbers
wstring[] linesOf(size_t count, size_t units, bool head, const wstring[] words)
{
    import std.conv : to;
    import std.format : format;
    import std.random : Random, uniform;

    auto random = Random(1);
    auto lines = new wstring[count];
    foreach (k, ref line; lines)
    {
        if (head)
            line = format!"2026-12-17 10:%02d:%02d.%03d INFO  [net] "w(k / 60_000 % 60, k / 1000 % 60, k % 1000);
        while (line.length < units)
            line ~= uniform(0, 5, random) == 0 ? uniform(0, 100_000, random).to!wstring ~ " "
                : words[uniform(0, $, random)] ~ " ";
    }
    return lines;
}

void benchLines()
{
    import std.algorithm : map;
    import std.array : array;
    import std.utf : toUTF8;

    const latin = ["connected"w, "id="w, "to"w, "10.0.0.5:443"w, "after"w, "retries"w, "socket"w, "timeout"w];
    const cyrillic = ["ошибка"w, "соединения"w, "с"w, "сервером:"w, "таймаут,"w, "повтор"w, "из"w, "😀"w];
    static struct Kind { string name; wstring[] lines; }
    foreach (kind; [Kind("ascii", linesOf(4096, 80, true, latin)), Kind("short ascii", linesOf(4096, 6, false, latin)),
        Kind("ascii, then cyrillic", linesOf(4096, 100, true, cyrillic)),
        Kind("cyrillic", linesOf(4096, 70, false, cyrillic)), Kind("ascii, 32 000 units", linesOf(16, 32_000, true, latin))])
    {
        auto expected = kind.lines.map!(l => l.toUTF8).array;
        auto little = kind.lines.map!(l => Utf16Bytes!(ByteOrder.little)(bytesOf!(ByteOrder.little)(l))).array;
        auto big = kind.lines.map!(l => Utf16Bytes!(ByteOrder.big)(bytesOf!(ByteOrder.big)(l))).array;
        writefln("lines, %-20s units %8.1f ns (exact %8.1f), little %8.1f ns (exact %8.1f), big %8.1f ns", kind.name,
            nsEach(kind.lines, expected, false), nsEach(kind.lines, expected, true),
            nsEach(little, expected, false), nsEach(little, expected, true), nsEach(big, expected, false));
    }
}

void main()
{
    import std.utf : toUTF8;

    benchLines();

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
            sink += writeUtf8(text, buffer[]).written;
        const nogc = watch.peek.total!"msecs";
        writefln("%s: toUTF8 %s ms, appended %s ms, utf8Of %s ms, writeUtf8 %s ms (%s)", k ? "cyrillic+emoji" : "ascii",
            std_, appended, exact, nogc, sink % 7);
    }
    const string[3] utf8Texts = ["2026-12-17 10:20:30.123 INFO  [conn] connected id=48716 to 10.0.0.5:443 after 3 retries",
        "Ошибка соединения с сервером: таймаут 30 с, повтор 3 из 5 😀 id=48716",
        "2026-12-17 10:20:30.123 WARN  bad \xFF\xFE bytes \xC3\x41 and \xE5\xA5 cut id=48716 \xD0"];
    foreach (k, text; utf8Texts)
    {
        import std.utf : toUTF16;

        wchar[512] buffer;
        if (k < 2)
            assert(buffer[0 .. writeUtf16(text, buffer[]).written] == text.toUTF16
                && buffer[0 .. $ - copyUtf8toBefore(text, buffer[]).length] == text.toUTF16);
        size_t sink;
        auto watch = StopWatch(AutoStart.yes);
        if (k < 2)
            foreach (_; 0 .. times)
                sink += text.toUTF16.length;
        const std_ = watch.peek.total!"msecs";
        watch.reset;
        foreach (_; 0 .. times)
            sink += copyUtf8toBefore(text, buffer[]).length;
        const before = watch.peek.total!"msecs";
        watch.reset;
        foreach (_; 0 .. times)
            sink += writeUtf16(text, buffer[]).written;
        const nogc = watch.peek.total!"msecs";
        writefln("%s: toUTF16 %s ms, copyUtf8to before %s ms, writeUtf16 %s ms (%s)",
            ["ascii", "cyrillic+emoji", "bad bytes"][k], k < 2 ? std_ : -1, before, nogc, sink % 7);
    }
}
