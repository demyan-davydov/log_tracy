//! InvestigationId: an investigation of an MCP server as its parts know it (its fields, the logs it holds):
//! a counter of the server, never used again. Apart from the stores keyed by it, so that each takes no other.
module mcp.investigation_id;

//! An investigation of a server: a counter of the server, never used again
struct InvestigationId
{
    uint id;
}
