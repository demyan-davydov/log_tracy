//! What columns the template of a text log would give (formats/custom_text/template_guess), for real logs:
//! of each file the format it is detected as today, the template its first 64 KB tell, how many of its
//! lines it splits and a few of them split. For judging by eye whether the columns are right.
//!
//! ldc2 -O2 -i -preview=in -preview=dip1000 -preview=dtorfields -Iengine/source -Iutils/source
//!     scripts/utils/template_check.d -of=build/tools/template_check   (+ the import paths of dub: dub describe)
//! build/tools/template_check [--rows 3] [--none] <log>...
//!
//! --none: also the files with no columns, and those of a format of their own; without it only the logs no other format knows, those with columns.
module template_check;

import std.algorithm : map, min;
import std.array : join;
import std.getopt : getopt;
import std.stdio : File, writefln;
import std.string : lineSplitter;

import formats.custom_text.line_template : LineFields;
import formats.custom_text.template_guess : guessTemplate;
import formats.registry : detectedFormatId, detectionHeadSize;

void main(string[] args)
{
    size_t rows = 3;
    bool none;
    getopt(args, "rows", &rows, "none", &none);
    foreach (path; args[1 .. $])
    {
        const(ubyte)[] head;
        try
            head = File(path, "rb").rawRead(new ubyte[detectionHeadSize]);
        catch (Exception e)
        {
            writefln("%s\n  not read: %s", path, e.msg); // a log deleted meanwhile
            continue;
        }
        const format = detectedFormatId(path, head);
        const text = cast(const(char)[]) head;
        const guess = guessTemplate(text);
        if (!none && ((format != "text" && format != "custom-text") || !guess.text.length))
            continue;
        writefln("%s\n  now: %s\n  template: %s%s\n  lines %s, records %s, split %s", path, format,
            guess.text.length ? guess.text : "-", guess.dateOrderUnknown ? "   (day or month first: not told)" : "",
            guess.lines, guess.records, guess.matched);
        if (!guess.text.length)
            continue;
        size_t shown;
        LineFields f;
        foreach (line; text.lineSplitter)
            if (shown < rows && guess.made.split(line, f))
            {
                ++shown;
                writefln("    %s | %s | %s", f.level, f.fields[0 .. f.count].join(" | "), f.rest[0 .. min($, 70)]);
            }
    }
}
