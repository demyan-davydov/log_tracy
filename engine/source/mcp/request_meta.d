//! The two kinds of request of the MCP protocol (docs/stories/mcp-stateless.md): of a legacy session agreed by
//! `initialize`, or stateless (revision 2026-07-28), carrying its version, its client and the client's capabilities in
//! `_meta`, served alone. It tells a stateless request, reads and checks its `_meta`, names the headers of HTTP that
//! must say what it does (the relay sends them, the transport checks them), and writes what a stateless result adds
//! (`resultType`, the server in `_meta`, the cache fields of a list); what the server answers is mcp/session's.
module mcp.request_meta;

import mcp.json_rpc : ErrorCode, RequestError;
import std.json : JSONValue;

//! The versions an `initialize` agrees on, the latest first
immutable string[] legacyProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

//! The versions a request carrying them in `_meta` may name, the latest first
immutable string[] statelessProtocolVersions = ["2026-07-28"];

//! How long a client may keep a list it got (`ttlMs` of server/discover and tools/list): the tools of a server don't
//! change while it runs, the client asks again once it connects anew. A trial value
enum long listTtlMs = 3_600_000;

//! What `_meta` of a stateless request says; RequestMeta.init stands for a request of a legacy session
struct RequestMeta
{
    string protocolVersion; // empty: a request of a legacy session
    string clientName; // empty if the client didn't say
    string clientVersion;
    JSONValue capabilities; // the client's, an object

    //! @returns true for a stateless request: one read by requestMeta
    bool stateless() const pure nothrow @nogc @safe
    {
        return protocolVersion.length != 0;
    }

    //! @returns true if the client of the request takes an answer as a task of MCP (the extension
    //!   tasksExtension among its capabilities); a request of a legacy session never does
    bool wantsTasks() const
    {
        if (!stateless)
            return false;
        const extensions = memberOf(capabilities, "extensions");
        return extensions && memberOf(*extensions, tasksExtension) !is null;
    }
}

//! The extension of MCP that answers a call later, as a task (tasks/get): the name a client and the server declare
enum string tasksExtension = "io.modelcontextprotocol/tasks";

//! The keys of `_meta` of a stateless request and its result
private enum
{
    versionKey = "io.modelcontextprotocol/protocolVersion",
    clientKey = "io.modelcontextprotocol/clientInfo",
    capabilitiesKey = "io.modelcontextprotocol/clientCapabilities",
    serverKey = "io.modelcontextprotocol/serverInfo",
}

//! @returns true if `params` of a request carry a protocol version in `_meta`: a stateless request
bool isStateless(const JSONValue params)
{
    return statelessVersion(params) !is null;
}

//! @returns the protocol version `params` of a request carry in `_meta`; null if none: a request of a legacy session
string statelessVersion(const JSONValue params)
{
    const meta = memberOf(params, "_meta");
    return meta ? stringOf(*meta, versionKey) : null;
}

//! @returns the headers of HTTP a stateless request of `method` with `params`, of the version `version_`, carries:
//!   its version, its method and, for tools/call, the tool (if it names one), for tasks/get, tasks/cancel and
//!   tasks/update the task (taskId). The relay sends them; the transport checks a request against them
string[2][] statelessHeaders(string version_, string method, const JSONValue params)
{
    string[2][] headers = [["MCP-Protocol-Version", version_], ["Mcp-Method", method]];
    if (method == "tools/call")
    {
        if (const tool = stringOf(params, "name"))
            headers ~= ["Mcp-Name", tool];
    }
    else if (method == "tasks/get" || method == "tasks/cancel" || method == "tasks/update")
    {
        if (const task = stringOf(params, "taskId"))
            headers ~= ["Mcp-Name", task];
    }
    return headers;
}

//! @returns the data of an error for a version `requested` the server doesn't speak: the versions it does
JSONValue unsupportedVersionData(string requested)
{
    JSONValue data = ["requested": requested];
    data["supported"] = JSONValue(statelessProtocolVersions.dup);
    return data;
}

//! @brief Reads `_meta` of a stateless request (isStateless).
//! @throws RequestError for a version this server doesn't speak (unsupportedProtocolVersion, with the versions it
//!   speaks) or no capabilities of the client (invalidParams)
RequestMeta requestMeta(const JSONValue params)
{
    import std.algorithm.searching : canFind;
    import std.json : JSONType;

    const meta = memberOf(params, "_meta");
    RequestMeta read;
    read.protocolVersion = statelessVersion(params);
    if (!statelessProtocolVersions.canFind(read.protocolVersion))
        throw new RequestError(ErrorCode.unsupportedProtocolVersion, "Unsupported protocol version",
            unsupportedVersionData(read.protocolVersion));
    const capabilities = memberOf(*meta, capabilitiesKey);
    if (!capabilities || capabilities.type != JSONType.object)
        throw new RequestError(ErrorCode.invalidParams, "The request names no capabilities of the client: _meta needs "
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
    result["capabilities"]["extensions"] = [tasksExtension: JSONValue(string[string].init)];
    if (instructions.length)
        result["instructions"] = instructions;
    markCacheable(result);
    markComplete(result, name, version_);
    return result;
}

//! @brief Marks `result` of a stateless request complete, the server named in its `_meta`
void markComplete(ref JSONValue result, string name, string version_)
{
    result["resultType"] = "complete";
    JSONValue meta = memberOf(result, "_meta") ? result["_meta"] : JSONValue(string[string].init);
    meta[serverKey] = ["name": name, "version": version_];
    result["_meta"] = meta;
}

//! @brief Marks `result`, the fields of a task of MCP (mcp/mcp_tasks), as the answer of a call by its task, of the
//! server named `name`, `version_`
void markTask(ref JSONValue result, string name, string version_)
{
    markComplete(result, name, version_);
    result["resultType"] = "task";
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

@("isStateless: a version in _meta is a stateless request; no _meta, or _meta without it, a legacy one")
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

    auto e = collectException!RequestError(requestMeta(paramsOf(`{"io.modelcontextprotocol/protocolVersion":
        "1900-01-01", "io.modelcontextprotocol/clientCapabilities": {}}`)));
    assert(e !is null && e.code == ErrorCode.unsupportedProtocolVersion);
    assert(e.data["requested"].str == "1900-01-01");
    assert(e.data["supported"].array.length == 1 && e.data["supported"][0].str == "2026-07-28",
        "a legacy version is no answer to a stateless request: " ~ e.data.toString);
}

@("requestMeta: a legacy version in _meta is refused too")
unittest
{
    import std.exception : collectException;

    auto e = collectException!RequestError(requestMeta(paramsOf(`{"io.modelcontextprotocol/protocolVersion":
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
        auto e = collectException!RequestError(requestMeta(paramsOf(meta)));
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

@("statelessVersion: the version in _meta; null for a request without it")
unittest
{
    assert(statelessVersion(paramsOf(claudeMeta)) == "2026-07-28");
    assert(statelessVersion(paramsOf(`{"io.modelcontextprotocol/protocolVersion": "1900-01-01"}`)) == "1900-01-01",
        "a version it doesn't speak is still one: requestMeta refuses it");
    assert(statelessVersion(paramsOf(`{"progressToken": 3}`)) is null);
    assert(statelessVersion(JSONValue(null)) is null);
}

@("statelessHeaders: the task for tasks/get, tasks/cancel and tasks/update")
unittest
{
    foreach (method; ["tasks/get", "tasks/cancel", "tasks/update"])
        assert(statelessHeaders("2026-07-28", method, parseJSON(`{"taskId": "t-1"}`))
            == [["MCP-Protocol-Version", "2026-07-28"], ["Mcp-Method", method], ["Mcp-Name", "t-1"]], method);
    assert(statelessHeaders("2026-07-28", "tasks/get", parseJSON(`{}`)).length == 2, "no task named");
}

@("RequestMeta.wantsTasks: the extension of tasks among the capabilities of the client")
unittest
{
    assert(requestMeta(paramsOf(claudeMeta)).wantsTasks);
    foreach (capabilities; [`{}`, `{"extensions": {}}`, `{"extensions": 1}`, `{"extensions": {"other": {}}}`])
        assert(!requestMeta(paramsOf(`{"io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": ` ~ capabilities ~ `}`)).wantsTasks, capabilities);
    assert(!RequestMeta.init.wantsTasks, "a request of a legacy session");
}

@("markTask: a result of the kind task, naming the server")
unittest
{
    JSONValue task = ["taskId": "t"];
    markTask(task, "log-tracy", "1.2.3");
    assert(task["resultType"].str == "task" && task["_meta"][serverKey]["name"].str == "log-tracy");
}

@("discoverResult: the extension of tasks declared")
unittest
{
    const result = discoverResult("log-tracy", "1.2.3", null);
    assert(result["capabilities"]["extensions"]["io.modelcontextprotocol/tasks"].object.length == 0);
}

@("statelessHeaders: the version and the method; the tool for tools/call only")
unittest
{
    assert(statelessHeaders("2026-07-28", "tools/list", parseJSON(`{}`))
        == [["MCP-Protocol-Version", "2026-07-28"], ["Mcp-Method", "tools/list"]]);
    assert(statelessHeaders("2026-07-28", "tools/call", parseJSON(`{"name": "run_script"}`))
        == [["MCP-Protocol-Version", "2026-07-28"], ["Mcp-Method", "tools/call"], ["Mcp-Name", "run_script"]]);
    assert(statelessHeaders("2026-07-28", "tools/call", parseJSON(`{"name": 7}`)).length == 2, "no tool named");
    assert(statelessHeaders("2026-07-28", "server/discover", parseJSON(`{"name": "x"}`)).length == 2);
}

@("unsupportedVersionData: the version asked and those it speaks")
unittest
{
    const data = unsupportedVersionData("1900-01-01");
    assert(data["requested"].str == "1900-01-01" && data["supported"][0].str == "2026-07-28");
}
