# The MCP adapter of debug builds

An AI client (Claude Code, MCP Inspector, any client of MCP) starts `log_tracy --mcp`
and talks to it through stdin and stdout. With a window running from the same folder (it
serves MCP itself: below), `--mcp` relays the messages to it: the model works with the
window the user looks at. With none, it says so in stderr and ends with code 1. A debug
build serves without a window with `--mcp --headless`: the program opens the logs the model
asks for, in documents of its own, and ends when the client closes its input. The window is
found by `mcp-endpoint.json` next to the settings of the program started: a client
configured with another copy of the program than the one running finds none.

In both modes stdout carries the
protocol only; everything else the program writes goes to stderr (without a window, a line
per message in and out: its method, id and size, never its content; relayed, what ends the
relay). The client is to read stderr (Claude Code and the inspector do): a client that keeps
the pipe but never reads it fills it after some 64 KB, and then the program waits on its next
line. A release build relays too; it answers `--mcp --headless` with an error.

## Build

```sh
node scripts/build.mjs        # → build/<platform>-<arch>-debug/log_tracy
```

The program runs from its build folder: the Sciter library lies next to it, though the MCP
mode doesn't load it. The paths below are of macOS on Apple silicon; take your own build
folder.

## Check it without a client

```sh
node scripts/utils/mcp-smoke.mjs    # builds, then initialize, tools/list, create_investigation, run_script in it (openLog, waits till it loads; list_investigations shows the log) (a field of the investigation kept, read, listed, deleted; a time and a table kept and read; a zone given to a log and let go; a chain of sets of one log; a table of groups kept and read, a histogram; windows of time and the records within them; runs by gaps as spans kept and read again), close_log (a log another investigation holds stays theirs, one let go is refused after), list_investigations, close_investigation
```

It opens `build/mcp-smoke.dlt` (made once by `gen-log`, or `--log <file>`), checks that stdout
holds JSON-RPC messages only and that the process ends with its input. The stderr of the
program goes to `build/mcp-smoke.log`.

## The server of the window

A running window serves MCP itself: on in a debug build, off in a release one, unless
`settings.json` says (`"mcp": {"enabled": true|false, "port": 47231, "token": "..."}`, the
token made once). Its output says `mcp MCP server at http://127.0.0.1:47231/mcp`; a port
taken is said there too, and the window runs without the server. Next to the settings it
writes `mcp-endpoint.json` (its pid, port and token, its owner's only), removed at its exit.
The scans of agents run on a pool of their own, set in the same section:
`"agentThreads": "half"|"max"|N` (half the cores by default; a number above the cores is half),
`"agentPriority": "low"|"normal"` (low: the window's scans go first) and `"agentFullSpeed":
true|false` (while an agent scans, the system doesn't slow the program down in the background,
App Nap on macOS).
A copy run by `scripts/utils/app.mjs` has settings of its own: give it another port
(`--settings` with `{"mcp": {"port": 47299}}`) when your own copy has 47231.

```sh
curl -i http://127.0.0.1:47231/mcp -H 'Authorization: Bearer <token of settings.json>' \
  -d '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}'
```

## Over HTTP, without a window

The same tools over the Streamable HTTP transport of MCP, on a port of this machine; the
program serves every client that connects, a session each, until Ctrl+C:

```sh
build/osx-aarch64-debug/log_tracy --mcp-http=8765   # --mcp-http alone: any free port
```

It says `MCP over HTTP at http://127.0.0.1:8765/mcp, header Authorization: Bearer <token>` in
stderr, then a line per message. The token is new each run: every request carries it, or it
is answered 401 (a program of another user of this machine reaches the port too). Only
clients of this machine are served: a `Host` or an `Origin` of another one is answered 403.
By hand:

```sh
curl -i http://127.0.0.1:8765/mcp -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer <token>' \
  -d '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}'
```

The response names the session in `Mcp-Session-Id`: send that header with every later
request. A request of protocol revision 2026-07-28 needs no session: its version, client and
capabilities go in `_meta`, and its headers say what it is (a client that knows that revision
sends it first, `server/discover`, and falls back to `initialize` if it is refused):

```sh
curl -i http://127.0.0.1:8765/mcp -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer <token>' -H 'MCP-Protocol-Version: 2026-07-28' -H 'Mcp-Method: tools/list' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

A client that declares the extension of tasks (`"clientCapabilities":{"extensions":{"io.modelcontextprotocol/tasks":{}}}`)
gets a `run_script` that runs longer than 10 s by default as a task: the answer has `"resultType":"task"` and a
`taskId`. Ask for it until its `status` is no longer `working`; a completed one carries the answer of the call in
`result`, kept 10 minutes after the program ended by default (both trial values of `TaskSettings`) (`tasks/cancel` with the same params cancels it):

```sh
curl -i http://127.0.0.1:8765/mcp -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer <token>' -H 'MCP-Protocol-Version: 2026-07-28' -H 'Mcp-Method: tasks/get' \
  -H 'Mcp-Name: <taskId>' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tasks/get","params":{"taskId":"<taskId>","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

Claude Code: `claude mcp add --transport http log-tracy-http
http://127.0.0.1:8765/mcp --header "Authorization: Bearer <token>"`, with the program running
(the token changes with each run: add it again).

## MCP Inspector

The inspector of the MCP project, a web page that lists the tools and calls them by hand
(Node.js; `npx` downloads it the first time):

```sh
npx @modelcontextprotocol/inspector /abs/path/to/build/osx-aarch64-debug/log_tracy --mcp --headless
```

## Claude Code

Add the server to Claude Code, for this project only (`--scope project` writes `.mcp.json`
to share it; the default `local` keeps it to you):

```sh
claude mcp add log-tracy-debug -- /abs/path/to/build/osx-aarch64-debug/log_tracy --mcp
# or without a window: ... log_tracy --mcp --headless
```

Then, in a new Claude Code session, ask about a log by its absolute path: «open
/logs/case2.dlt and find what goes wrong». `/mcp` shows the server and its tools. Remove it
with `claude mcp remove log-tracy-debug`.

A rebuild while a client runs the program fails to replace it on Windows; elsewhere the
client keeps running the old one until it starts the server again.

## Windows

Not checked yet: whether the stdio of the client reaches a program built for the window
subsystem (`/SUBSYSTEM:WINDOWS`). The adapter is compiled for Windows (`check-windows`).
