//! Where a finding of an AI session leads (docs/stories/mcp.md, «Этап 10»): to the tab of its
//! log, to its file opened anew in the finding's format, or nowhere, and why. The numbers of
//! a finding are of one reading of a file: the same file, unchanged, read in the same format.
//! Those of a stream are of its document alone: its bytes can't be read again.
module ui.finding_jump;

import log_core.log_format : FormatChoice;
import utils.file_stamp : FileStamp;
import utils.interval_set : Interval;

//! Where a finding leads
enum FindingJump : ubyte
{
    tab, /// the tab of its file, read in its format
    open, /// its file, opened in its format: no tab has it
    formatDiffers, /// the tab of its file reads it in another format: other numbers
    fileChanged, /// the file is not as it was read: other numbers
    fileMissing, /// the file is gone
    streamClosed, /// the tab of the stream was closed, or opened anew: other numbers
    trimmed, /// its records went with the head of the stream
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

//! Where a finding of a stream leads, by the tab of the document its numbers are of
//! @param then - the generation of the document when they were taken (DocumentStore.generation)
//! @param now - the generation now, 0 if no tab has the document
//! @param last - the last record of the finding
//! @param firstLeft - the first record left of the stream (DocumentState.firstRecord)
FindingJump streamJump(uint then, uint now, size_t last, size_t firstLeft) pure nothrow @nogc @safe
{
    if (now != then)
        return FindingJump.streamClosed;
    return last < firstLeft ? FindingJump.trimmed : FindingJump.tab;
}

//! @returns the first range of `records` (ascending) that has records not before `firstLeft`, from the first of them:
//!   where a jump to a finding goes (a file keeps all its records: `firstLeft` is 0), the records it selects
Interval rangeLeft(in Interval[] records, size_t firstLeft) pure nothrow @nogc @safe
{
    foreach (r; records)
        if (r.last >= firstLeft)
            return Interval(r.first < firstLeft ? firstLeft : r.first, r.last);
    assert(false, "none of its records is left: it leads nowhere");
}

@("rangeLeft: the first range of a finding left of its stream, from the first record left")
unittest
{
    static immutable records = [Interval(2, 3), Interval(6, 8)];
    assert(rangeLeft(records, 0) == Interval(2, 3) && rangeLeft(records, 3) == Interval(3, 3));
    assert(rangeLeft(records, 4) == Interval(6, 8) && rangeLeft(records, 7) == Interval(7, 8));
}

@("streamJump: the tab of the same document, not once it was closed or opened anew, nor once its records went")
unittest
{
    assert(streamJump(1, 1, 7, 0) == FindingJump.tab);
    assert(streamJump(1, 1, 7, 7) == FindingJump.tab, "one of its records is left");
    assert(streamJump(1, 1, 7, 8) == FindingJump.trimmed);
    assert(streamJump(1, 2, 7, 8) == FindingJump.streamClosed, "opened anew: numbered anew");
    assert(streamJump(1, 0, 7, 0) == FindingJump.streamClosed, "no tab has it");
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
