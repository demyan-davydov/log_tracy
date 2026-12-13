//! InvestigationId: an investigation of an MCP session as the session's parts know it (its fields, the logs it holds):
//! a counter of the session, never used again. Apart from the stores keyed by it, so that each takes no other.
module mcp.investigation_id;

//! An investigation of a session: a counter of the session, never used again
struct InvestigationId
{
    uint id;
}
