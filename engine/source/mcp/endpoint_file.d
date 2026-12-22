//! The file of a window serving MCP: where the window listens and its token, next to its
//! settings (`mcp-endpoint.json`), so that `log_tracy --mcp` of the same folder finds it
//! (docs/stories/mcp.md, «Порт, токен, поиск окна»). The window writes it once its port is
//! listened on and removes it at its exit; a file of a process that is gone (a crash) counts
//! as none. It holds the token: its owner's only. A window whose server the user turned off
//! writes that instead (Endpoint.off), so `--mcp` says so rather than «not running».
module mcp.endpoint_file;

//! The name of the file, in the folder of the settings
enum string endpointFileName = "mcp-endpoint.json";

//! Where a window serves MCP
struct Endpoint
{
    int pid; /// of the window's process
    ushort port; /// of 127.0.0.1
    string token; /// what every request carries
    bool off; /// the window runs, its server is turned off in its settings: no port, no token

    //! @returns the endpoint of a window of process `pid` whose server is turned off
    static Endpoint turnedOff(int pid) pure nothrow @nogc @safe
    {
        return Endpoint(pid, 0, null, true);
    }
}

//! @brief Writes the file at `path`, whole, its owner's only; a file there is replaced
//! @throws Exception if it can't be written
void writeEndpoint(string path, const Endpoint endpoint)
{
    import std.json : JSONValue;
    import utils.whole_file : writeWholeOwnerOnly;

    JSONValue json;
    json["pid"] = endpoint.pid;
    if (endpoint.off)
        json["off"] = true;
    else
    {
        json["port"] = endpoint.port;
        json["token"] = endpoint.token;
    }
    const text = json.toString;
    writeWholeOwnerOnly(path, (scope write) { write(cast(const(ubyte)[]) text); });
}

//! @returns true and the endpoint in `endpoint` if the file at `path` names one of a process
//!   that runs; false if there is no file, it can't be read, it names nothing, or its
//!   process is gone
bool findEndpoint(string path, out Endpoint endpoint)
{
    import utils.process_alive : processAlive;

    Endpoint read;
    if (!readEndpoint(path, read) || !processAlive(read.pid))
        return false;
    endpoint = read;
    return true;
}

// The endpoint the file at `path` names, whatever its process; false if none
private bool readEndpoint(string path, out Endpoint endpoint) nothrow
{
    import std.file : readText;
    import std.json : JSONType, parseJSON;

    try
    {
        const json = parseJSON(readText(path));
        if (json.type != JSONType.object)
            return false;
        const pid = "pid" in json, port = "port" in json, token = "token" in json, off = "off" in json;
        if (pid is null || pid.type != JSONType.integer || pid.integer < 1 || pid.integer > int.max)
            return false;
        if (off !is null && off.type == JSONType.true_)
        {
            endpoint = Endpoint.turnedOff(cast(int) pid.integer);
            return true;
        }
        if (pid is null || port is null || token is null || pid.type != JSONType.integer
                || port.type != JSONType.integer || token.type != JSONType.string)
            return false;
        if (port.integer < 1 || port.integer > ushort.max || token.str.length == 0
                || pid.integer < 1 || pid.integer > int.max)
            return false;
        endpoint = Endpoint(cast(int) pid.integer, cast(ushort) port.integer, token.str);
        return true;
    }
    catch (Exception)
        return false; // no file, not JSON
}

//! @brief Removes the file at `path` if it is of the process `pid`: a file another copy
//! wrote since stays. Whatever fails is left as it is
void removeEndpoint(string path, int pid) nothrow
{
    import std.file : remove;

    Endpoint written;
    if (!readEndpoint(path, written) || written.pid != pid)
        return;
    try
        remove(path);
    catch (Exception)
    {
    }
}

version (unittest)
{
    private string testFolder(string name)
    {
        import std.conv : to;
        import std.file : mkdirRecurse, tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;

        const folder = buildPath(tempDir, "endpoint_file_" ~ name ~ "_" ~ thisProcessID.to!string);
        mkdirRecurse(folder);
        return folder;
    }
}

@("writeEndpoint, findEndpoint: the endpoint written is found; the file is its owner's only")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = testFolder("write");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, endpointFileName);
    writeEndpoint(path, Endpoint(thisProcessID, 47_231, "0123456789abcdef0123456789abcdef"));
    Endpoint found;
    assert(findEndpoint(path, found), "found");
    assert(found == Endpoint(thisProcessID, 47_231, "0123456789abcdef0123456789abcdef"), found.port.stringof);
    version (Posix)
    {
        import std.conv : octal;
        import std.file : getAttributes;

        assert((getAttributes(path) & octal!777) == octal!600, "its owner's only");
    }
    writeEndpoint(path, Endpoint(thisProcessID, 50_000, "another"));
    assert(findEndpoint(path, found) && found.port == 50_000 && found.token == "another", "replaced");
}

@("findEndpoint: no file, a file that names nothing, a process gone: none")
unittest
{
    import std.conv : to;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import std.process : spawnProcess, thisProcessID, wait;

    const folder = testFolder("find");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, endpointFileName);
    Endpoint found;
    assert(!findEndpoint(path, found), "no file");
    const own = `{"pid": ` ~ thisProcessID.to!string; // a process that runs: the rest alone is what is wrong
    foreach (text; ["", "not json", `[1, 2]`, own ~ `}`, `{"pid": "x", "port": 1, "token": "t"}`,
            own ~ `, "port": 70000, "token": "t"}`, own ~ `, "port": 1, "token": ""}`])
    {
        write(path, text);
        assert(!findEndpoint(path, found), text);
    }
    version (Posix)
        auto child = spawnProcess(["true"]);
    else
        auto child = spawnProcess(["cmd", "/c", "exit"]);
    const gone = child.processID;
    wait(child);
    writeEndpoint(path, Endpoint(gone, 47_231, "token"));
    assert(!findEndpoint(path, found), "its process is gone: a crash left it");
    writeEndpoint(path, Endpoint(thisProcessID, 47_231, "token"));
    assert(findEndpoint(path, found), "the process runs");
}

@("removeEndpoint: the file of this process only")
unittest
{
    import std.file : exists, rmdirRecurse;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = testFolder("remove");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, endpointFileName);
    writeEndpoint(path, Endpoint(thisProcessID + 1, 47_231, "token"));
    removeEndpoint(path, thisProcessID);
    assert(exists(path), "another copy's file stays");
    writeEndpoint(path, Endpoint(thisProcessID, 47_231, "token"));
    removeEndpoint(path, thisProcessID);
    assert(!exists(path), "its own is removed");
    removeEndpoint(path, thisProcessID); // none: nothing to do, nothing thrown
}

@("writeEndpoint, findEndpoint: a window whose server the user turned off says so, with no port or token")
unittest
{
    import std.conv : to;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = testFolder("off");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, endpointFileName);
    writeEndpoint(path, Endpoint.turnedOff(thisProcessID));
    Endpoint found;
    assert(findEndpoint(path, found), "found: the window runs");
    assert(found.off && found.port == 0 && found.token == "", "off, nothing to connect to");
    write(path, `{"pid": ` ~ thisProcessID.to!string ~ `, "off": true, "port": 47231, "token": "t"}`);
    assert(findEndpoint(path, found) && found.off, "off wins");
    writeEndpoint(path, Endpoint(thisProcessID, 47_231, "token"));
    assert(findEndpoint(path, found) && !found.off, "served");
}
