//! The two eras of the MCP protocol as a request shows them (docs/stories/mcp-stateless.md): the legacy one, a
//! session agreed by `initialize`, and that of revision 2026-07-28, where every request carries its version, its
//! client and the client's capabilities in `_meta` and is served alone. It tells a request of the new era, reads and
//! checks its `_meta`, and writes what the new era adds to a result (`resultType`, the server in `_meta`, the
//! cache fields of a list); what the server answers is mcp/session's.
module mcp.request_meta;

import mcp.json_rpc : ErrorCode;
import std.json : JSONValue;

//! The versions an `initialize` agrees on, the latest first
immutable string[] legacyProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

//! The versions a request carrying them in `_meta` may name, the latest first
immutable string[] statelessProtocolVersions = ["2026-07-28"];

//! How long a client may keep a list it got (`ttlMs` of server/discover and tools/list): the tools of a server don't
//! change while it runs, the client asks again once it connects anew. A trial value
enum long listTtlMs = 3_600_000;

//! What `_meta` of a request of the new era says
struct RequestMeta
{
    string protocolVersion;
    string clientName; // empty if the client didn't say
    string clientVersion;
    JSONValue capabilities; // the client's, an object
}

//! A request of the new era that can't be served: the error to answer it with
class MetaException : Exception
{
    ErrorCode code;
    JSONValue data; // null for none

    this(ErrorCode code, string msg, JSONValue data = JSONValue(null), string file = __FILE__, size_t line = __LINE__)
    {
        super(msg, file, line);
        this.code = code;
        this.data = data;
    }
}

//! The keys of `_meta` of a request and of a result in the new era
private enum
{
    versionKey = "io.modelcontextprotocol/protocolVersion",
    clientKey = "io.modelcontextprotocol/clientInfo",
    capabilitiesKey = "io.modelcontextprotocol/clientCapabilities",
    serverKey = "io.modelcontextprotocol/serverInfo",
}

//! @returns true if `params` of a request carry a protocol version in `_meta`: a request of the new era
bool isStateless(const JSONValue params)
{
    import std.json : JSONType;

    const meta = memberOf(params, "_meta");
    if (!meta)
        return false;
    const version_ = memberOf(*meta, versionKey);
    return version_ && version_.type == JSONType.string;
}

//! @brief Reads `_meta` of a request of the new era (isStateless).
//! @throws MetaException for a version this server doesn't speak (unsupportedProtocolVersion, with the versions it
//!   speaks) or no capabilities of the client (invalidParams)
RequestMeta requestMeta(const JSONValue params)
{
    import std.algorithm.searching : canFind;
    import std.json : JSONType;

    const meta = memberOf(params, "_meta");
    RequestMeta read;
    read.protocolVersion = meta ? stringOf(*meta, versionKey) : null;
    if (!statelessProtocolVersions.canFind(read.protocolVersion))
    {
        JSONValue data = ["requested": read.protocolVersion];
        data["supported"] = JSONValue(statelessProtocolVersions.dup);
        throw new MetaException(ErrorCode.unsupportedProtocolVersion, "Unsupported protocol version", data);
    }
    const capabilities = memberOf(*meta, capabilitiesKey);
    if (!capabilities || capabilities.type != JSONType.object)
        throw new MetaException(ErrorCode.invalidParams, "The request names no capabilities of the client: _meta needs "
            ~ capabilitiesKey);
    read.capabilities = *capabilities;
    if (const client = memberOf(*meta, clientKey))
    {
        read.clientName = stringOf(*client, "name");
        read.clientVersion = stringOf(*client, "version");
    }
    return read;
}

//! @returns the result of server/discover for a server named `name`, `version_`, with `instructions` for the model
//!   (empty for none)
JSONValue discoverResult(string name, string version_, string instructions)
{
    JSONValue result = ["supportedVersions": JSONValue(statelessProtocolVersions.dup)];
    result["capabilities"] = ["tools": JSONValue(string[string].init)];
    if (instructions.length)
        result["instructions"] = instructions;
    markCacheable(result);
    markComplete(result, name, version_);
    return result;
}

//! @brief Marks `result` of a request of the new era complete, the server named in its `_meta`
void markComplete(ref JSONValue result, string name, string version_)
{
    result["resultType"] = "complete";
    JSONValue meta = memberOf(result, "_meta") ? result["_meta"] : JSONValue(string[string].init);
    meta[serverKey] = ["name": name, "version": version_];
    result["_meta"] = meta;
}

//! @brief Adds to `result` (a list) how long a client may keep it and that it is the client's own
void markCacheable(ref JSONValue result)
{
    result["ttlMs"] = listTtlMs;
    // Not "public": the server is reached with a token, what it lists is for its own clients
    result["cacheScope"] = "private";
}

// The member `name` of `json` if it is an object that has it
private const(JSONValue)* memberOf(const ref JSONValue json, string name)
{
    import std.json : JSONType;

    return json.type == JSONType.object ? name in json.object : null;
}

// The string member `name` of `json`; empty if it has none
private string stringOf(const ref JSONValue json, string name)
{
    import std.json : JSONType;

    const member = memberOf(json, name);
    return member && member.type == JSONType.string ? member.str : null;
}

version (unittest)
{
    import std.json : parseJSON;

    private JSONValue paramsOf(string meta)
    {
        return parseJSON(`{"name": "x", "_meta": ` ~ meta ~ `}`);
    }

    private enum claudeMeta = `{"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientInfo": {"name": "claude-code", "title": "Claude Code", "version": "2.1.345"},
        "io.modelcontextprotocol/clientCapabilities": {"extensions": {"io.modelcontextprotocol/tasks": {}}}}`;
}

@("isStateless: a version in _meta is the new era; no _meta, or _meta without it, is the legacy one")
unittest
{
    assert(isStateless(paramsOf(claudeMeta)));
    assert(!isStateless(parseJSON(`{"protocolVersion": "2025-11-25"}`)), "initialize");
    assert(!isStateless(paramsOf(`{"progressToken": 3}`)), "a call of a legacy session");
    assert(!isStateless(paramsOf(`{"io.modelcontextprotocol/protocolVersion": 7}`)), "not a text");
    assert(!isStateless(JSONValue(null)) && !isStateless(parseJSON(`[1]`)));
}

@("requestMeta: the version, the client and its capabilities")
unittest
{
    const meta = requestMeta(paramsOf(claudeMeta));
    assert(meta.protocolVersion == "2026-07-28");
    assert(meta.clientName == "claude-code" && meta.clientVersion == "2.1.345");
    assert("io.modelcontextprotocol/tasks" in meta.capabilities["extensions"].object);
}

@("requestMeta: a client that doesn't name itself is served")
unittest
{
    const meta = requestMeta(paramsOf(`{"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {}}`));
    assert(meta.clientName.length == 0 && meta.protocolVersion == "2026-07-28");
}

@("requestMeta: a version it doesn't speak is refused with the versions it speaks and the one asked")
unittest
{
    import std.exception : collectException;

    auto e = collectException!MetaException(requestMeta(paramsOf(`{"io.modelcontextprotocol/protocolVersion":
        "1900-01-01", "io.modelcontextprotocol/clientCapabilities": {}}`)));
    assert(e !is null && e.code == ErrorCode.unsupportedProtocolVersion);
    assert(e.data["requested"].str == "1900-01-01");
    assert(e.data["supported"].array.length == 1 && e.data["supported"][0].str == "2026-07-28",
        "a legacy version is no answer to a request of the new era: " ~ e.data.toString);
}

@("requestMeta: a legacy version in _meta is refused too")
unittest
{
    import std.exception : collectException;

    auto e = collectException!MetaException(requestMeta(paramsOf(`{"io.modelcontextprotocol/protocolVersion":
        "2025-11-25", "io.modelcontextprotocol/clientCapabilities": {}}`)));
    assert(e !is null && e.code == ErrorCode.unsupportedProtocolVersion);
}

@("requestMeta: no capabilities of the client, or not an object, is refused")
unittest
{
    import std.exception : collectException;

    foreach (meta; [`{"io.modelcontextprotocol/protocolVersion": "2026-07-28"}`,
            `{"io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": 1}`])
    {
        auto e = collectException!MetaException(requestMeta(paramsOf(meta)));
        assert(e !is null && e.code == ErrorCode.invalidParams, meta);
    }
}

@("discoverResult: the versions, the tools, the instructions, the server, how long to keep it")
unittest
{
    const result = discoverResult("log-tracy", "1.2.3", "Logs by number.");
    assert(result["resultType"].str == "complete");
    assert(result["supportedVersions"].array.length == 1 && result["supportedVersions"][0].str == "2026-07-28");
    assert("tools" in result["capabilities"].object);
    assert(result["instructions"].str == "Logs by number.");
    assert(result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"].str == "log-tracy");
    assert(result["_meta"]["io.modelcontextprotocol/serverInfo"]["version"].str == "1.2.3");
    assert(result["ttlMs"].integer == listTtlMs && result["cacheScope"].str == "private");
}

@("discoverResult: no instructions, no field")
unittest
{
    assert("instructions" !in discoverResult("log-tracy", "1.2.3", null).object);
}

@("markComplete: resultType and the server in _meta, the rest kept")
unittest
{
    auto result = parseJSON(`{"tools": []}`);
    markComplete(result, "log-tracy", "1.2.3");
    assert(result["resultType"].str == "complete" && result["tools"].array.length == 0);
    assert(result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"].str == "log-tracy");
}

@("markCacheable: ttlMs and cacheScope")
unittest
{
    auto result = parseJSON(`{"tools": []}`);
    markCacheable(result);
    assert(result["ttlMs"].integer == listTtlMs && result["cacheScope"].str == "private");
}
