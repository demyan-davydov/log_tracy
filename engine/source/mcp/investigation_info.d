//! InvestigationInfo: an investigation open or closing as Investigations lists it, a plain record: for the answers to
//! the model and for the page of the window, which take no part of the store.
module mcp.investigation_info;

import core.time : MonoTime;
import mcp.caller : Caller;
import mcp.investigation_id : InvestigationId;
import std.datetime.systime : SysTime;

//! An investigation as it is listed
struct InvestigationInfo
{
    InvestigationId id;
    string name;
    string goal;
    SysTime created;
    SysTime lastRun; //!< when its last program started (list_investigations: "last run"); SysTime.init: none yet
    Caller lastCaller; //!< of the last call that named it: create_investigation, run_script, close_log, set_investigation_result
    SysTime lastCallAt; //!< when that call came
    //! when it was last made, named by a call (create, check, noteResultCall, close_log) or a program of it ended:
    //! idle since (closeIdle), unless a program of it runs. Not lastRun, the start of its last program the model is told
    MonoTime lastActivity;
    size_t running; //!< its programs running now, as list and closing tell
}
