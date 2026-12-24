//! The commands that connect an AI client to the MCP server of the window (Settings offers them): the text of each, the
//! path of the program quoted for the shell or as a string of JSON. Whether a server runs is not asked.
module ui.connect_commands;

//! The commands that add the server of the window to an AI client, each for every project of
//! the user (`opencode` and `json` blocks to paste, not commands). All but `http` run the
//! program with `--mcp`, relayed to the window running: no port, no token
struct ConnectCommands
{
    string stdio; /// Claude Code
    string codex; /// Codex (OpenAI)
    string gemini; /// Gemini CLI
    string vscode; /// VS Code (GitHub Copilot)
    string opencode; /// OpenCode: the block of `mcp.servers` (its config V2) for its opencode.json; not a command
    string json; /// the block of `mcpServers` for the clients of a JSON file (Cursor, Claude Desktop...); not a command
    string http; /// to the port, with the token; not shown for now (HTTP clients aren't offered)
}

//! @returns the commands that add the server to each AI client, for every project of the user
//! @param program - the path of the executable
//! @param windows - the commands are for the shells of Windows: paths quoted in "
ConnectCommands connectCommands(string program, ushort port, string token, bool windows) pure @safe
{
    import mcp.http_path : mcpPath;
    import std.format : format;

    const path = shellWord(program, windows);
    ConnectCommands commands;
    commands.stdio = format!"claude mcp add --scope user log-tracy -- %s --mcp"(path);
    commands.codex = format!"codex mcp add log-tracy -- %s --mcp"(path);
    // `--` before --mcp: else Gemini CLI takes it for an option of its own
    commands.gemini = format!"gemini mcp add --scope user log-tracy %s -- --mcp"(path);
    const server = `{"name":"log-tracy","command":` ~ jsonString(program) ~ `,"args":["--mcp"]}`;
    commands.vscode = "code --add-mcp " ~ shellQuoted(server, windows);
    commands.opencode = "{\n  \"mcp\": {\n    \"servers\": {\n      \"log-tracy\": {\n        \"type\": \"local\",\n"
        ~ "        \"command\": [" ~ jsonString(program) ~ ", \"--mcp\"]\n      }\n    }\n  }\n}";
    commands.json = "{\n  \"mcpServers\": {\n    \"log-tracy\": {\n      \"command\": " ~ jsonString(program)
        ~ ",\n      \"args\": [\"--mcp\"]\n    }\n  }\n}";
    commands.http = format!`claude mcp add --scope user --transport http log-tracy http://127.0.0.1:%s%s --header "Authorization: Bearer %s"`(
        port, mcpPath, token);
    return commands;
}

// `text` as a string of JSON
private string jsonString(string text) pure @safe
{
    import std.format : format;

    string json = `"`;
    foreach (char c; text)
    {
        if (c == '"' || c == '\\')
            json ~= ['\\', c];
        else if (c < 0x20)
            json ~= format!"\\u%04x"(c);
        else
            json ~= c;
    }
    return json ~ `"`;
}

// `word` quoted as one word of a shell, whatever it has
private string shellQuoted(string word, bool windows) pure @safe
{
    import std.array : replace;

    return windows ? `"` ~ word.replace(`"`, `\"`) ~ `"` : "'" ~ word.replace("'", `'\''`) ~ "'";
}

// `word` as one word of a shell: as it is if plain, else quoted
private string shellWord(string word, bool windows) pure @safe
{
    import std.algorithm.searching : all;
    import std.ascii : isAlphaNum;

    if (word.length && word.all!(c => c.isAlphaNum || c == '/' || c == '\\' || c == ':' || c == '.' || c == '_'
            || c == '-' || c == '+'))
        return word;
    return shellQuoted(word, windows);
}

@("connectCommands: Claude Code over stdio by the path of the program, over HTTP by port and token; paths quoted")
unittest
{
    auto mac = connectCommands("/Users/Jo Doe/Applications/LogTracy.app/Contents/MacOS/log_tracy", 47_231, "abc", false);
    assert(mac.stdio == `claude mcp add --scope user log-tracy -- '/Users/Jo Doe/Applications/LogTracy.app/Contents/MacOS/log_tracy' --mcp`,
        mac.stdio);
    assert(mac.http == `claude mcp add --scope user --transport http log-tracy http://127.0.0.1:47231/mcp`
        ~ ` --header "Authorization: Bearer abc"`, mac.http);
    assert(connectCommands("/opt/dlt/log_tracy", 1, "t", false).stdio
        == `claude mcp add --scope user log-tracy -- /opt/dlt/log_tracy --mcp`, "a plain path as it is");
    assert(connectCommands("/home/o'neil/log_tracy", 1, "t", false).stdio
        == `claude mcp add --scope user log-tracy -- '/home/o'\''neil/log_tracy' --mcp`, "a quote in it");
    assert(connectCommands(`C:\Program Files\Log Tracy\log_tracy.exe`, 1, "t", true).stdio
        == `claude mcp add --scope user log-tracy -- "C:\Program Files\Log Tracy\log_tracy.exe" --mcp`, "Windows");
    assert(connectCommands(`C:\dlt\log_tracy.exe`, 1, "t", true).stdio
        == `claude mcp add --scope user log-tracy -- C:\dlt\log_tracy.exe --mcp`);
}

@("connectCommands: Codex, Gemini CLI and VS Code run the program with --mcp too, for every project of the user")
unittest
{
    auto mac = connectCommands("/Users/Jo Doe/log_tracy", 1, "t", false);
    assert(mac.codex == `codex mcp add log-tracy -- '/Users/Jo Doe/log_tracy' --mcp`, mac.codex);
    assert(mac.gemini == `gemini mcp add --scope user log-tracy '/Users/Jo Doe/log_tracy' -- --mcp`, mac.gemini);
    assert(mac.vscode == `code --add-mcp '{"name":"log-tracy","command":"/Users/Jo Doe/log_tracy","args":["--mcp"]}'`,
        mac.vscode);
    assert(connectCommands("/home/o'neil/log_tracy", 1, "t", false).vscode
        == `code --add-mcp '{"name":"log-tracy","command":"/home/o'\''neil/log_tracy","args":["--mcp"]}'`, "a quote in it");
    auto win = connectCommands(`C:\Program Files\Log Tracy\log_tracy.exe`, 1, "t", true);
    assert(win.codex == `codex mcp add log-tracy -- "C:\Program Files\Log Tracy\log_tracy.exe" --mcp`, win.codex);
    assert(win.vscode == `code --add-mcp "{\"name\":\"log-tracy\",\"command\":\"C:\\Program Files\\Log Tracy\\log_tracy.exe\",`
        ~ `\"args\":[\"--mcp\"]}"`, win.vscode);
}

@("connectCommands: the universal block of mcpServers runs the program with --mcp, its path a string of JSON")
unittest
{
    assert(connectCommands("/Users/Jo Doe/log_tracy", 1, "t", false).json == `{
  "mcpServers": {
    "log-tracy": {
      "command": "/Users/Jo Doe/log_tracy",
      "args": ["--mcp"]
    }
  }
}`);
    auto win = connectCommands(`C:\Program Files\Log "Tracy"\log_tracy.exe`, 1, "t", true);
    assert(win.json == `{
  "mcpServers": {
    "log-tracy": {
      "command": "C:\\Program Files\\Log \"Tracy\"\\log_tracy.exe",
      "args": ["--mcp"]
    }
  }
}`, win.json);
}

@("connectCommands: the block of OpenCode is its `mcp.servers` (V2), a local server whose command is an array of the program and --mcp")
unittest
{
    assert(connectCommands("/Users/Jo Doe/log_tracy", 1, "t", false).opencode == `{
  "mcp": {
    "servers": {
      "log-tracy": {
        "type": "local",
        "command": ["/Users/Jo Doe/log_tracy", "--mcp"]
      }
    }
  }
}`);
    auto win = connectCommands(`C:\Program Files\Log Tracy\log_tracy.exe`, 1, "t", true);
    assert(win.opencode == `{
  "mcp": {
    "servers": {
      "log-tracy": {
        "type": "local",
        "command": ["C:\\Program Files\\Log Tracy\\log_tracy.exe", "--mcp"]
      }
    }
  }
}`, win.opencode);
}
