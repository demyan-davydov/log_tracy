//! What SessionLogs and SessionTabs (mcp/logs, mcp/session_tabs) tell of a log: a log of the session at one moment
//! (LogInfo), and why one is not to be had (NoSuchLog, NotShared). Apart from both, which each import.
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
    bool renumbered; // read anew since an answer last said so (SessionLogs.noteOf): numbers of earlier answers may be wrong
    FormatChoice choice; // the format it was read in, to read it so again
    FileStamp stamp; // of its file when the session opened it: its numbers are of that file
    immutable(TaskId)[] owners; // the tasks that hold it; none for a tab looked at (SessionLogs.look)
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
