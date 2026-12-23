//! Where a finding of an AI session leads (docs/stories/mcp.md, «Этап 10»): to the tab of its
//! log, to its file opened anew in the finding's format, or nowhere, and why. The numbers of
//! a finding are of one reading of a file: the document its tab still shows, or the same file, unchanged, read in the
//! same format.
//! Those of a stream are of its document alone: its bytes can't be read again.
module ui.finding_jump;

import log_core.log_format : FormatChoice;
import utils.file_stamp : FileStamp;

//! Where a finding leads
enum FindingJump : ubyte
{
    tab, /// the tab that still shows the reading of its numbers, or that of its file, read in its format
    open, /// its file, opened in its format: no tab has it
    formatDiffers, /// the tab of its file reads it in another format: other numbers
    fileChanged, /// the file is not as it was read, and no tab shows that reading: other numbers
    fileMissing, /// the file is gone
    streamClosed, /// the tab of the stream was closed, or opened anew: other numbers
    trimmed, /// its records went with the head of the stream
}

//! @param then - the file when the server opened it, or found it read anew (LogInfo.stamp)
//! @param now - the file now
//! @param choice - the format the finding's numbers are of
//! @param tab - the format of the tab of the file; null if no tab has it
//! @param sameReading - a tab shows the very reading the numbers are of: they hold however the file changed since (a
//!   log that grows), so `then`, `choice` and `tab` aren't looked at; a file that is gone is still fileMissing
FindingJump findingJump(in FileStamp then, in FileStamp now, in FormatChoice choice, const(FormatChoice)* tab,
    bool sameReading) pure nothrow @nogc @safe
{
    if (!now.exists)
        return FindingJump.fileMissing;
    if (sameReading)
        return FindingJump.tab;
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

    static FindingJump findingJump(FileStamp then, FileStamp now, FormatChoice choice, const(FormatChoice)* tab) =>
        .findingJump(then, now, choice, tab, false);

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

@("findingJump: the tab of the very reading the numbers are of, though the file grew since; not once it is gone")
unittest
{
    import std.datetime.systime : SysTime;

    const then = FileStamp(true, 100, SysTime(1_000_000_000)), grown = FileStamp(true, 120, SysTime(2_000_000_000));
    auto dlt = FormatChoice("dlt", 0);
    assert(findingJump(then, grown, dlt, &dlt, true) == FindingJump.tab);
    assert(findingJump(then, FileStamp.init, dlt, &dlt, true) == FindingJump.fileMissing);
}
