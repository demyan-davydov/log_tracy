//! What InvestigationLogs and UserTabs (mcp/logs, mcp/user_tabs) tell of a log: a log of the server at one moment
//! (LogInfo), and why one is not to be had (NoSuchLog, NotShared); where a log that is a file sent in another came
//! from (AttachedFrom: named by mcp/log_texts.attachedText). Apart from both, which each import.
module mcp.log_info;

import core.time : Duration;
import domain.document : DocumentState;
import domain.document_id : DocumentId;
import log_core.log_format : ColumnInfo, FormatChoice, FormatInfo;
import mcp.tool_error : ToolError;
import mcp.investigation_id : InvestigationId;
import utils.file_stamp : FileStamp;

//! A log of the server, at one moment
struct LogInfo
{
    DocumentId id;
    string path; // as resolved when it was opened
    FormatInfo format;
    const(ColumnInfo)[] columns;
    DocumentState state;
    Duration elapsed; // since the server opened it
    uint generation; // of the document (DocumentStore.generation): one more each time it is read anew
    bool renumbered; // read anew since an answer last said so (InvestigationLogs.renumberedSaid): numbers of earlier answers may be wrong
    FormatChoice choice; // the format it was read in, to read it so again
    FileStamp stamp; // of its file when the server opened it, or found it read anew: its numbers are of that file
    immutable(InvestigationId)[] owners; // the investigations that hold it; none for a tab looked at (InvestigationLogs.look)
    AttachedFrom attachedFrom; // of a file sent in another log (InvestigationLogs.openAttachedLog): where it came from

    //! @returns the name of the file of the log that stays when it is opened again: its path; of a file sent in a log,
    //! `attachment 0 of <the name of that log>`, its path being of one opening. A model reads it too:
    //! the zones an answer says are kept (run_script)
    string fileKey() const pure
    {
        import std.format : format;

        return attachedFrom.isSet ? format!"attachment %s of %s"(attachedFrom.file, attachedFrom.parentKey) : path;
    }
}

//! Where a log that is a file sent in another log came from (InvestigationLogs.openAttachedLog); none for another log
struct AttachedFrom
{
    DocumentId parent; // invalid: no file of a log
    uint generation; // of the parent when the file was read: the same file of the parent read anew is another
    size_t file; // its id in the catalog of the parent
    bool complete; // every packet came (AttachmentState.complete): else it is its bytes up to its first missing packet
    ulong bytes; // written
    ulong size; // as the parent says, 0 if unknown
    string format; // the id of the format it was asked in, null: detected; another format is another log
    size_t inTurn; // packets that had come without a gap from the first as it was written (Attachment.inTurn): with
                   // more of them by now it has more bytes
    string parentKey; // LogInfo.fileKey of the parent

    //! @returns true if the log is a file of another
    bool isSet() const pure nothrow @nogc
    {
        return parent.isValid;
    }

    //! @returns true if all of the file is there: every packet came, with all the bytes told
    bool whole() const pure nothrow @nogc
    {
        import domain.attachments : missingBytesOf;

        return complete && missingBytesOf(size, bytes) == 0;
    }
}

//! The user doesn't share the state of the app (or there is no window): no tab is read
final class NotShared : ToolError
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! A log the server doesn't have (none of that id, one it closed, a tab no longer a tab),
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
