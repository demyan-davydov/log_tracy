//! ToolError: how a tool, or a store it asks, refuses a call. Apart from the tool (mcp/tool): the stores throw it and
//! know nothing of the tools.
module mcp.tool_error;

//! Thrown by a tool for a call it can't do (an argument out of range, no such log): the
//! model gets its message as the result of the call, marked an error, and can call again
class ToolError : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}
