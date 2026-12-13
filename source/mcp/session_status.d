//! What is told of MCP sessions apart from them: why one ended (SessionEnd, for the transports) and the logs the
//! investigations of a server hold as the user sees them (SessionLog). The user sees the work of the sessions in the
//! journal of their server (mcp/work_journal), not the sessions.
module mcp.session_status;

import mcp.investigation_id : InvestigationId;

//! Why a session ended
enum SessionEnd : ubyte
{
    none, /// it goes on
    client, /// its client ended it (or the client went away)
    idle, /// no request for too long
    server, /// the server stopped (or restarted)
    refused, /// its `initialize` was refused: it never began, nobody sees it
}

//! A log the investigations of a server hold, as the user sees it (SharedWork.heldLogs)
struct SessionLog
{
    uint id;
    string path; // shown: of a file sent in a log, "attachment 4 of log 3" (its file is a copy in the temp folder)
    const(InvestigationId)[] owners; // the investigations that hold it
}
