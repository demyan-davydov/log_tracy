//! The path of the MCP endpoint over HTTP: for the transport, which serves it, and for whoever names or calls it without
//! the server (the relay of `--mcp`, the commands that connect a client). Apart, so that these take none of the transport.
module mcp.http_path;

//! The path of the endpoint
enum string mcpPath = "/mcp";
