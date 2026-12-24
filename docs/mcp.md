# Ask an AI About Your Logs: the MCP Server

Log Tracy has an MCP server: Claude Code, Codex, Gemini CLI, VS Code and any other client of the
[Model Context Protocol](https://modelcontextprotocol.io) work with your logs through the window you
have open. Ask in the chat as you would ask a colleague: «the log in my tab has a failure around
14:32, find out what happened», «compare the startup in these two logs», «how often does the
watchdog fire, and what comes before it».

The model sees your tabs as you see them: their logs, filters, search, the records you selected
and anchored. What it finds it pins as findings; you see them in the window and go to their
records with a click.

## Built to Save Tokens

A log of gigabytes never enters the conversation, and neither does a page of it. The usual way to
let a model at a log is tools that return lines (search, grep, read a range), and the model reads
them to think: the context fills up, the bill grows, and the answer comes from the part of the log
that fit. Log Tracy does it the other way round:

- **Programs instead of lines.** The model writes a short JavaScript program (`run_script`), and Log
  Tracy runs it over the whole log on its own engine: finds, filters, counts, groups, relates
  records by time, joins several logs. Only the answer comes back: a few numbers, a small table,
  the records that matter. One call instead of a dozen round trips through the context.
- **Intermediate results stay in the app.** What a program found is kept in its investigation
  (`investigation.errors = ...`) and the next program starts from it, without sending the records
  back and forth.
- **Few tools, short descriptions.** Eleven tools in all, so the list costs little in every request.
- **Stable record numbers.** A record has the same number in every answer, the window and the
  findings, so the model refers to it instead of quoting it again.
- **Long work in the background.** A program running longer than 10 seconds becomes an MCP task:
  the client waits for it without holding the conversation (Claude Code shows it as a background
  task).

The engine is the one of the window, and the scans run in parallel on a pool of their own: on a
log of 1 GB (9 million records) a count by application or the top messages take well under a
second once the log is loaded.

## Connect a Client

1. Settings, MCP Server: **Turn On**. The server listens on this machine only (`127.0.0.1`) and
   asks every client for a token; release builds keep it off until you turn it on.
2. Under **Connect a Client** pick Claude Code, Codex, Gemini CLI or VS Code, copy the command and
   run it in a terminal once (any of them works whatever model it runs: Claude Code on DeepSeek
   too). For Claude Code it looks like this:

   ```sh
   claude mcp add --scope user log-tracy -- /Applications/LogTracy.app/Contents/MacOS/log_tracy --mcp
   ```

   For OpenCode pick **OpenCode**: a block of `mcp.servers` (its config V2) for its global
   `opencode.json`, `~/.config/opencode/` on macOS and Linux (if the file has `mcp.servers`
   already, add only the `log-tracy` entry to it).

   For other clients (Cursor, Claude Desktop, Cline, Windsurf, Qwen Code...) pick **Universal**:
   a block of `mcpServers` to paste in the client's file of MCP servers. If the file has
   `mcpServers` already, add only the `log-tracy` entry to it.

   The client starts `log_tracy --mcp`, which finds the running window and relays the client to
   it: the model works with the window you look at. With no window open the connection fails and
   says so, rather than opening a hidden copy.
3. Start a new session of the client and ask about a log in your tabs, or about a file by its
   absolute path.

## What You See in the Window

The **MCP Server** page shows what the AI clients do. With a log open it is a page of the bottom panel;
without one, the button **MCP Server** at the bottom of the start screen opens it in the whole window. It
shows the state of the server and the clients of the last hour, and lists:

- **Findings**: records of a log with the model's comment. Click a range and the records are
  selected in the log. You can name a finding to the model by its number.
- **Investigations**: one per question, with its goal, its logs, its result and its findings.
  The result is the model's own word on the question: the answer, its conclusions and how sure it
  is of each, what it checked and what it didn't. The number of a finding in it scrolls to the finding, the
  record numbers after it go to the records. Close one to
  let its logs and data go. Its head says how long it took, from its first call to the end of its
  latest (pauses included), the work of the server in brackets, and an estimate of the tokens the
  tools gave the model and took from it: the characters of the calls divided by 3.5, so the model
  spends more than that.
- **The journal of calls**: every program the model ran, its code and how it ended.

**Limits** in the same section of Settings set how much of the machine the model's scans take:
half the cores by default, low priority so that the window goes first, and whether to keep full
speed while the app is in the background.

## The Tools

| Tool | What it does |
|---|---|
| `create_investigation` | A scope for one question, with its goal. |
| `run_script` | Runs a program over the logs and returns its answer. |
| `describe_script_api` | The functions and objects a program calls, by name, as TypeScript declarations. |
| `list_investigations`, `close_investigation` | The investigations of the server, and letting one go. |
| `close_log` | Lets one log of an investigation go. |
| `list_tabs` | The user's tabs: logs, filters, search, selected and anchored records, whether a tab is sorted by time. |
| `add_finding`, `list_findings`, `remove_finding` | Findings the user sees in the window. |
| `set_investigation_result` | What an investigation came to: the answer, the conclusions with how sure each is, what was checked. |

Programs read DLT, logcat, syslog, text, pcap and every other format of the window, logs in
archives, and logs among the files sent inside a DLT log.

## For Developers

Debug modes, the HTTP transport, the protocol revisions the server speaks and how to check it by
hand: [mcp-debug.md](mcp-debug.md). How it was designed: [stories/mcp.md](stories/mcp.md),
[stories/scripts.md](stories/scripts.md) (in Russian).
