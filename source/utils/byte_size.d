//! The size of some bytes as people read it ("95.4 MB", or "95.4MB"), made on the stack (utils/short_line): nothrow, @nogc, by integer
//! arithmetic. The one rule of it for the texts of MCP (mcp/log_texts `bytesText`) and the cells of the log table (ui/row_cells).
module utils.byte_size;

import utils.short_line : ShortLine;

//! What stands between the number of a size and its unit: a space ("113.9 MB", the texts of MCP) or nothing ("113.9MB", the
//! labels of the log table)
enum UnitGap
{
    space,
    none,
}

//! @returns `bytes` as people read them: below 1024 the number and `bytesUnit` ("500 bytes", "500 B"), else in the largest
//!   unit of 1024 it reaches (KB, MB, GB, TB) with one decimal, rounded to the nearest tenth (a tie to the even one):
//!   "113.9 MB". A unit up as soon as the size rounded reaches 1024 of the unit: 1023.95 KB is "1.0 MB", not "1024.0 KB"
ShortLine byteSizeText(ulong bytes, const(char)[] bytesUnit, UnitGap gap) pure nothrow @nogc
{
    static immutable string[4] units = ["KB", "MB", "GB", "TB"];
    const between = gap == UnitGap.space ? " " : "";
    ShortLine text;
    if (bytes < 1024)
    {
        text.dec(bytes).put(between).put(bytesUnit);
        return text;
    }
    ulong unit = 1024;
    foreach (i, name; units)
    {
        const tenths = tenthsOf(bytes, unit);
        if (tenths < 10_240 || i + 1 == units.length)
        {
            text.dec(tenths / 10).put(".").dec(tenths % 10).put(between).put(name);
            break;
        }
        unit *= 1024;
    }
    return text;
}

// `bytes` in tenths of `unit`, rounded to the nearest one, a tie to the even one (as a decimal of a double is printed)
private ulong tenthsOf(ulong bytes, ulong unit) pure nothrow @nogc @safe
{
    const scaled = bytes % unit * 10; // below ten units: no overflow
    auto tenths = bytes / unit * 10 + scaled / unit;
    const rest = scaled % unit * 2;
    if (rest > unit || rest == unit && tenths % 2 == 1)
        ++tenths;
    return tenths;
}

@("byteSizeText: bytes below a kilobyte in the unit asked, then a tenth of the largest unit it reaches")
unittest
{
    string of(ulong bytes) { return byteSizeText(bytes, "bytes", UnitGap.space).text.idup; }

    assert(of(0) == "0 bytes" && of(1023) == "1023 bytes");
    assert(byteSizeText(500, "B", UnitGap.space).text == "500 B", "the unit of bytes is the caller's");
    assert(byteSizeText(500, "B", UnitGap.none).text == "500B" && byteSizeText(119_437_516, "B", UnitGap.none).text == "113.9MB",
        "the unit next to the number");
    assert(of(1024) == "1.0 KB" && of(1536) == "1.5 KB" && of(2048) == "2.0 KB");
    assert(of(119_437_516) == "113.9 MB");
    assert(of(1_048_524) == "1023.9 KB" && of(1_048_525) == "1.0 MB", "a unit up once the rounded size reaches 1024");
    assert(of(1_048_550) == "1.0 MB");
    assert(of(5 * 1024UL * 1024 * 1024) == "5.0 GB" && of(3 * 1024UL * 1024 * 1024 * 1024) == "3.0 TB");
    assert(of(ulong.max) == "16777216.0 TB", "past the largest unit: more of it");
    assert(of(1126) == "1.1 KB" && of(1075) == "1.0 KB", "to the nearest tenth");
    assert(of(1024 + 256) == "1.2 KB" && of(1024 + 768) == "1.8 KB", "a tie to the even tenth");
}
