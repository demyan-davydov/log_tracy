//! What SessionLogs and SessionTabs (mcp/logs, mcp/session_tabs) tell of a log: a log of the session at one moment
//! (LogInfo), and why one is not to be had (NoSuchLog, NotShared); where a log that is a file sent in another came
//! from (AttachedFrom) and how it is named (attachedText, attachedName). Apart from both, which each import.
module mcp.log_info;

import core.time : Duration;
import domain.document : DocumentState;
import domain.document_id : DocumentId;
import log_core.log_format : ColumnInfo, FormatChoice, FormatInfo;
import mcp.session : ToolError;
import mcp.task_id : TaskId;
import utils.file_stamp : FileStamp;

//! A log of the session, at one moment
struct LogInfo
{
    DocumentId id;
    string path; // as resolved when it was opened
    FormatInfo format;
    const(ColumnInfo)[] columns;
    DocumentState state;
    Duration elapsed; // since the session opened it
    uint generation; // of the document (DocumentStore.generation): one more each time it is read anew
    bool renumbered; // read anew since an answer last said so (SessionLogs.markSaid): numbers of earlier answers may be wrong
    FormatChoice choice; // the format it was read in, to read it so again
    FileStamp stamp; // of its file when the session opened it: its numbers are of that file
    immutable(TaskId)[] owners; // the tasks that hold it; none for a tab looked at (SessionLogs.look)
    AttachedFrom attachedFrom; // of a file sent in another log (SessionLogs.openAttachedLog): where it came from
}

//! Where a log that is a file sent in another log came from (SessionLogs.openAttachedLog); none for another log
struct AttachedFrom
{
    DocumentId parent; // invalid: no file of a log
    uint generation; // of the parent when the file was read: the same file of the parent read anew is another
    size_t file; // its id in the catalog of the parent
    bool whole; // every packet came: else it is its bytes up to its first missing packet
    ulong bytes; // written
    ulong size; // as the parent says, 0 if unknown
    string format; // the id of the format it was asked in, null: detected; another format is another log

    //! @returns true if the log is a file of another
    bool isSet() const pure nothrow @nogc
    {
        return parent.isValid;
    }
}

//! @returns how a log that is a file sent in another is named: `attachment 4 of log 3`, and how much of it there is if
//!   not all: `, incomplete: bytes [0, 6) of 9`
string attachedText(in AttachedFrom from) pure
{
    import std.format : format;

    auto text = format!"attachment %s of log %s"(from.file, from.parent.toInt);
    if (!from.whole)
        text ~= from.size ? format!", incomplete: bytes [0, %s) of %s"(from.bytes, from.size)
            : format!", incomplete: bytes [0, %s)"(from.bytes);
    return text;
}

//! @returns the name the copy of a file sent in a log was written under, without its `<n>-` (mcp/attachment_files):
//!   the name the file had as fileNameOf made it fit for a file of this system when the copy was written, so not
//!   always that name
string attachedName(string path) pure @safe
{
    import std.path : baseName;
    import std.string : indexOf;

    const name = baseName(path);
    const dash = name.indexOf('-');
    return dash < 0 ? name : name[dash + 1 .. $];
}

//! The user doesn't share the state of the app (or there is no window): no tab is read
final class NotShared : ToolError
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! A log the session doesn't have (none of that id, one it closed, a tab no longer a tab),
//! told apart by its type, not its text
final class NoSuchLog : ToolError
{
    uint log;

    this(uint log, string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
        this.log = log;
    }
}
