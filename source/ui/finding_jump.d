//! Where a finding of an AI session leads (docs/stories/mcp.md, «Этап 10»): to the tab of its
//! log, to its file opened anew in the finding's format, or nowhere, and why. The numbers of
//! a finding are of one reading of a file: the same file, unchanged, read in the same format.
module ui.finding_jump;

import log_core.log_format : FormatChoice;
import utils.file_stamp : FileStamp;

//! Where a finding leads
enum FindingJump : ubyte
{
    tab, /// the tab of its file, read in its format
    open, /// its file, opened in its format: no tab has it
    formatDiffers, /// the tab of its file reads it in another format: other numbers
    fileChanged, /// the file is not as it was read: other numbers
    fileMissing, /// the file is gone
}

//! @param then - the file when the finding's numbers were taken
//! @param now - the file now
//! @param choice - the format the finding's numbers are of
//! @param tab - the format of the tab of the file; null if no tab has it
FindingJump findingJump(in FileStamp then, in FileStamp now, in FormatChoice choice, const(FormatChoice)* tab)
    pure nothrow @nogc @safe
{
    if (!now.exists)
        return FindingJump.fileMissing;
    if (now != then)
        return FindingJump.fileChanged;
    if (tab is null)
        return FindingJump.open;
    return *tab == choice ? FindingJump.tab : FindingJump.formatDiffers;
}

@("findingJump: the tab of the same reading, else the file opened; another format, a changed or a gone file lead nowhere")
unittest
{
    import core.time : seconds;
    import log_core.text_encoding : TextEncoding;
    import std.datetime.systime : SysTime;

    const then = FileStamp(true, 100, SysTime(1_000_000_000));
    const dlt = FormatChoice("dlt", 0);
    auto same = dlt, otherVariant = FormatChoice("dlt", 1), text = FormatChoice("plain-text", 0);
    assert(findingJump(then, then, dlt, &same) == FindingJump.tab);
    assert(findingJump(then, then, dlt, null) == FindingJump.open);
    assert(findingJump(then, then, dlt, &otherVariant) == FindingJump.formatDiffers);
    assert(findingJump(then, then, dlt, &text) == FindingJump.formatDiffers);
    auto utf16 = FormatChoice("plain-text", 0, TextEncoding.utf16le);
    assert(findingJump(then, then, text, &utf16) == FindingJump.formatDiffers, "another encoding");

    assert(findingJump(then, FileStamp(true, 120, then.modified), dlt, &same) == FindingJump.fileChanged);
    assert(findingJump(then, FileStamp(true, 100, then.modified + 1.seconds), dlt, null) == FindingJump.fileChanged);
    assert(findingJump(then, FileStamp.init, dlt, &same) == FindingJump.fileMissing);
}
