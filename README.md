# Log Tracy

**A modern DLT viewer, and a viewer for Android logcat, SOME/IP and other logs.** Built for
digging into a failure, not just watching log levels go by.

Log Tracy is for automotive and embedded developers, test and integration engineers: anyone
who gets a DLT capture with a bug report and has to find out what happened. It opens DLT
(AUTOSAR Diagnostic Log and Trace), Android logcat, syslog and text logs of many gigabytes on
macOS, Linux and Windows. It is free and open source, an alternative to COVESA DLT Viewer.

[Download the latest release](https://github.com/demyan-davydov/log_tracy/releases/latest)

![Log Tracy: a DLT log searched for four expressions, each in a color of its own; found messages are tinted, anchored ones are marked in the log and in the results](docs/images/screenshot.png)

## Ask an AI About Your Logs (MCP)

Log Tracy has an MCP server: Claude Code, Codex, Gemini CLI, VS Code, OpenCode, Cursor, Claude
Desktop and other AI clients investigate your logs through the window you have open. They see your tabs with their filters,
search and anchors, and pin what they find as findings you open with a click.

**Built to save tokens.** The log never enters the conversation. Instead of reading lines, the
model writes a short program; Log Tracy runs it over the whole log, gigabytes and all, and returns
only the answer: a few numbers, a small table, the records that matter. Intermediate results stay
in the app for the next question, and long scans run as background tasks.

Turn it on in Settings, MCP Server, and copy the command for your client from there. More:
[docs/mcp.md](docs/mcp.md).

## Why Log Tracy

- **Start investigating immediately.** Open a log and read it while it is still being
  indexed: records appear as they are found, and filters and search work on them right away.
- **Built for huge logs.** Open files of 20 GB and more: a log is not loaded into memory as
  a whole, filters and search run on all cores, and the window stays responsive.
- **Read the whole message.** A long message wraps to the width of the window and its row
  grows to fit it, so there is no scrolling sideways to read it. The text itself is not
  changed.
- **Search the way you think.** Type a word and it becomes a chip of its own. Several chips
  find any of them, each highlighted in its own color; join chips with `&` to find them
  together in one message. A chip can be a regular expression (`.*`) or match case (`Aa`),
  each on its own. The results are listed under the log, which stays in view.
- **Filter and color by rules.** Rules on any column show, hide or color messages. DLT logs
  also take `.dlf` filter files.
- **Keep the key events in sight.** Anchors are bookmarks that stay in the search results
  whatever you search for. Select one there, and the log scrolls to it with the messages
  around it.
- **Open logs straight from archives.** Zip, tar, tar.gz and gz open like a folder, with no
  unpacking by hand, even when split into volumes. Pick the logs you need from the archive's
  tree; the rows appear while the file is still being unpacked.
- **See the files sent in a DLT log.** Files carried by the DLT File Transfer service are
  collected in a list: view a picture or the whole text of a file, then Copy or Save it, with
  the window staying responsive.
- **Read SOME/IP, in DLT and in captures.** SOME/IP messages of DLT network traces and of
  pcap/pcapng captures become one readable line: service, method, type, session, return code,
  Service Discovery entries. Load a FIBEX of services, and payloads get names and decoded
  parameters.
- **Pick up where you left off.** Each recent file remembers its format, filters, anchors,
  search history and FIBEX, and the application keeps your settings.

## Investigating a Failure

1. A tester reports a failure and attaches a DLT log.
2. Open the file and start reading; there is no need to wait for the indexing to end.
3. Search for the component, the error and the suspicious words together, one chip each, and
   add rules to hide the noise or color what you watch for.
4. Anchor the important messages and read what happened before and after each of them.
5. Come back later: the filters, anchors and past searches of the file are still there.

Log Tracy gets you from a huge capture to the messages that explain the failure.

## DLT

- Binary DLT, protocol versions 1 and 2.
- **Non-verbose messages decoded.** Load the FIBEX of the firmware (a file or a folder of
  them) on the File Info page: non-verbose messages get their AppId, CtxId, level and text,
  and filters and search work on them. The log is shown while the FIBEX is being read.
- **Files sent in the log, shown in full.** Files that the DLT File Transfer service carried
  are collected on the File Info page: a list with the name, type, size and date of each file,
  a picture or the whole text of a file in view, Copy and Save (in the background, so the
  window stays responsive), and the arrow keys to go through the files.
- **Damaged records contained.** A damaged record doesn't swallow the ones after it.
- **Split messages joined.** A message that an application cut into pieces becomes one again:
  numbered parts (`1/3: `, `2/3: `, ...) and pieces cut at the 1024-byte limit of a logging
  buffer alike.

## SOME/IP

- **In DLT network traces and packet captures** (pcap, pcapng): one line per message, the
  header in columns for captures; errors and return codes other than E_OK are marked as
  errors.
- **Service Discovery:** Find, Offer, Subscribe and their acknowledgements, with IPv4 and IPv6
  endpoints.
- **Payloads decoded by a FIBEX of services:** service and method names, structures, arrays,
  enums, UTF-8 and UTF-16 strings, unions, bit fields, TLV (`DATA-ID`).
- **Split messages joined:** IP fragments and SOME/IP-TP segments become one row.

## Logs and Sources

- **Formats.** DLT, Android logcat, kernel log (dmesg), syslog, web server access logs, CAN
  traces (candump, Vector ASC), packet captures (pcap, pcapng, with SOME/IP) and plain text. The format is detected by the content; see
  [docs/formats.md](docs/formats.md).
- **Logs in archives.** Open a log straight from a zip, tar, tar.gz or gz archive, with no
  unpacking by hand: an archive opens like a folder. An archive split into volumes (`x.z01`… `x.zip`,
  `.001`…, `.aa`…) opens whole from any of them. A single log opens at once; with several,
  pick the ones you need from the archive's tree. The rows appear while the file is still
  being unpacked.
- **Live logs.** A log that is still being written grows on screen.
- **Live streams** (File, Open Stream): a TCP server, a local UDP port or a serial port,
  carrying DLT with or without storage headers, or text. A dropped TCP connection is made
  again.
- **Tabs.** Several logs open side by side, each with its own filters, search and anchors.
- **Your layout.** Table columns arranged per format, light and dark themes, translations.

## Download

The latest release, for macOS (Apple silicon and Intel, one universal build), Linux (x64, arm64) and Windows (x64):
[github.com/demyan-davydov/log_tracy/releases/latest](https://github.com/demyan-davydov/log_tracy/releases/latest).

- **macOS**: open the `.dmg` and drag Log Tracy into Applications, then open `sign.command`
  from the disk image once: the program isn't signed by Apple, and macOS won't start it
  otherwise.
- **Linux** (Debian, Ubuntu): `sudo apt install ./LogTracy-<version>-linux-<arch>.deb`, where
  `<arch>` is `x64` or `arm64`.
- **Windows**: unpack the `.zip` anywhere and run `log_tracy.exe`. The program isn't signed:
  on the first start SmartScreen warns about it, "More info", then "Run anyway".

---

## Building

Log Tracy is written in D with the [Sciter](https://sciter.com) UI framework.

```sh
node scripts/build.mjs            # debug build for this machine (fetches and unpacks its Sciter library from Git LFS)
node scripts/run.mjs              # build and start
node scripts/test.mjs             # the tests: D unittests, JS tests
node scripts/build.mjs dist       # the distribution of this system and its installer, in build/dist/
```

`scripts/` holds these three; the tools of development (screenshots, driving the app, benchmarks,
translations, icons) are in `scripts/utils/`. Setting up the tools on each system and the other
commands: [docs/building.md](docs/building.md).

## Documentation

- [docs/mcp.md](docs/mcp.md): the MCP server: connecting an AI client, how it saves tokens,
  its tools.
- [docs/mcp-debug.md](docs/mcp-debug.md): the MCP server for developers: debug modes, HTTP, the
  protocol revisions.
- [docs/building.md](docs/building.md): building, testing, distributions.
- [docs/formats.md](docs/formats.md): the formats supported and planned.
- [docs/fibex.md](docs/fibex.md): what FIBEX is, how non-verbose DLT is decoded, the options
  considered.
- [docs/ui-guidelines.md](docs/ui-guidelines.md): visual standards of the interface.
- [docs/performance.md](docs/performance.md): measurements of indexing and table rendering.
- [docs/stories/](docs/stories/): the story of each feature, what was decided and why.
- [docs/experiments/](docs/experiments/): experiments and measurements decisions rest on, such
  as ways of working compared.
- [docs/backlog.md](docs/backlog.md): what was noticed and left for later.

## Repository Context

[`.ai/`](.ai/INDEX.md) holds the shared context of the repository, written for developers and
agents alike: how the code is built and where to start a change (`knowledge/`), the rules
every change and review follows (`rules/`), and recurring processes (`workflows/`). Agents
reach it through [AGENTS.md](AGENTS.md); [CLAUDE.md](CLAUDE.md) only imports it for Claude Code.

## License

The source code of Log Tracy is released under the [MIT License](LICENSE).

This Application uses Sciter Engine (http://sciter.com/), copyright Terra Informatica
Software, Inc. The Sciter binaries (`libs/`, and the copy shipped with the program) are
distributed as their authors publish them, on their own terms: the MIT License of Log Tracy
doesn't cover them. The C API binding in `sciter-capi/source/sciter/capi` follows the headers of the
Sciter SDK, which is under the [BSD 3-Clause License](sciter-capi/LICENSE).
