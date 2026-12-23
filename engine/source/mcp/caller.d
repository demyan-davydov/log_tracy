//! Caller: who calls a tool of the server, as the tools and the stores record it (an investigation, a finding, the
//! journal), and the client it is of, as its answers name it (clientText).
module mcp.caller;

//! What a client told about itself: in `initialize`, or in `_meta` of a stateless request
struct ClientInfo
{
    string name;
    string version_;
}

//! @returns `client` as the answers name it: `codex 0.9`; null for a client without a name
string clientText(const ClientInfo client) pure @safe
{
    return client.name.length == 0 ? null : client.version_.length ? client.name ~ " " ~ client.version_ : client.name;
}

@("clientText: the name and the version; none without a name")
unittest
{
    assert(clientText(ClientInfo("codex", "0.9")) == "codex 0.9" && clientText(ClientInfo("codex")) == "codex");
    assert(clientText(ClientInfo(null, "1")) is null);
}

//! Who a call of a tool comes from, as the tools record it (the investigation it names, the finding it adds)
struct Caller
{
    ClientInfo client; //!< of its request: in `_meta` (stateless), or `initialize` (a legacy session)
    uint session; //!< the legacy session of its request, as its owner keys it (McpSession); 0: none, a stateless one
}
