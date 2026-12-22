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

## Two eras of the protocol

The server speaks both (`docs/stories/mcp-stateless.md`), on every transport, and a client picks:

- **Revisions up to 2025-11-25**: `initialize` agrees on a version and opens a session (over HTTP named by the
  header `Mcp-Session-Id`); `ping` and `logging/setLevel` work in it.
- **Revision 2026-07-28**: no `initialize`, no session. Every request carries in its `params._meta` the version
  (`io.modelcontextprotocol/protocolVersion`), the capabilities of the client
  (`io.modelcontextprotocol/clientCapabilities`, required) and its name (`io.modelcontextprotocol/clientInfo`). Such
  a client asks `server/discover` first (the versions, the capabilities with the extension of tasks, the
  instructions; refused, it falls back to `initialize`). Every answer has `resultType`; `tools/list` has `ttlMs`
  and `cacheScope`. A call of `run_script` of a client that declares the extension of tasks
  (`"clientCapabilities":{"extensions":{"io.modelcontextprotocol/tasks":{}}}`) becomes a task of MCP when it runs
  longer than 10 s (`TaskSettings`, trial values): asked for by `tasks/get`, cancelled by `tasks/cancel` (below).

The state is the server's either way: the investigations with their logs and fields, the findings, the results of the
investigations and the journal of the calls are shared by every client of the server, whatever its era (`list_investigations` and `list_findings`
say which client called last). An investigation ends by `close_investigation`, from the window, after an hour
without calls (a trial value; `--mcp --headless` doesn't look, its one client ends it), or with the legacy session its last call came from. What shares one server: the window and every
`--mcp` relaying to it, its clients over HTTP too; `--mcp --headless` and `--mcp-http` each a process of their own.

## Build

```sh
node scripts/build.mjs        # → build/<platform>-<arch>-debug/log_tracy
```

The program runs from its build folder: the Sciter library lies next to it, though the MCP
mode doesn't load it. The paths below are of macOS on Apple silicon; take your own build
folder.

## Check it without a client

```sh
node scripts/utils/mcp-smoke.mjs    # builds, then a session of 2025-06-18: initialize, tools/list, describe_script_api (the text of RecordSet), create_investigation, run_script in it (openLog, waits till it loads; list_investigations shows the log) (a field of the investigation kept, read, listed, deleted; a time and a table kept and read; a zone given to a log and let go; a chain of sets of one log; a table of groups kept and read, a histogram; windows of time and the records within them; runs by gaps as spans kept and read again), close_log (a log another investigation holds stays theirs, one let go is refused after), list_investigations, set_investigation_result, close_investigation (its result read after); and requests of 2026-07-28 without a session in the same process: server/discover, tools/list, the investigation open seen without initialize (over stdio both eras share the one session of the process), a run_script of 11 s become a task and asked for by tasks/get, another cancelled by tasks/cancel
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
program serves every client that connects until Ctrl+C: a client of 2025 in a session of its own, every request of
2026-07-28 without one, all of them over the same investigations and findings:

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
capabilities go in `_meta`, and its headers say what it is: `MCP-Protocol-Version` (the version of `_meta`),
`Mcp-Method` (the method) and `Mcp-Name` (the tool of `tools/call`, the `taskId` of `tasks/*`).
A header that disagrees with the body (a version of 2026-07-28 in the header and none in `_meta` too) is answered 400
with -32020; a version in `_meta` the server doesn't know, the header the same, 400 with -32022 and the versions it
does. A client that knows that revision sends `server/discover` first and falls back to
`initialize` if it is refused:

```sh
curl -i http://127.0.0.1:8765/mcp -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer <token>' -H 'MCP-Protocol-Version: 2026-07-28' -H 'Mcp-Method: server/discover' \
  -d '{"jsonrpc":"2.0","id":0,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

```sh
curl -i http://127.0.0.1:8765/mcp -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer <token>' -H 'MCP-Protocol-Version: 2026-07-28' -H 'Mcp-Method: tools/list' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

A client that declares the extension of tasks (`"clientCapabilities":{"extensions":{"io.modelcontextprotocol/tasks":{}}}`)
gets a `run_script` that runs longer than 10 s by default as a task: the answer has `"resultType":"task"` and a
`taskId`. Ask for it until its `status` is no longer `working`; a completed one carries the answer of the call in
`result`, kept 10 minutes after the program ended by default (both trial values of `TaskSettings`). Closing the
connection of a request of 2026-07-28 cancels its call; a task outlives the connection of its `tools/call` and is
cancelled by `tasks/cancel` with the same params and headers (`Mcp-Method: tasks/cancel`), its status then
`cancelled` once its program stopped:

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
