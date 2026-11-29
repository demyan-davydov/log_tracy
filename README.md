# Log Tracy

A fast cross-platform viewer for DLT and text logs, made for getting to the bottom of an
incident in logs of many gigabytes.

![Log Tracy: a DLT log searched for three words, an anchored message among the results](docs/images/screenshot.png)

- **Fast on huge files.** Nothing is loaded into memory: a log of gigabytes opens at once,
  filters and search run on every core, their results show up while they are found, and the
  window never freezes.
- **Live logs.** A log still being written grows on screen, and a stream opens in a tab of
  its own: over TCP, UDP or a serial port, DLT with or without storage headers, or text.
  Filters and search work while it comes; the latest gigabyte of a stream is kept.
- **Advanced filtering and search.** Rules on any column show, hide or color messages. A
  search is several words and regular expressions at once, each found piece highlighted in
  its own color right in the text.
- **Anchors.** Mark the messages that matter and they stay in the search results whatever
  you search for: the key points of an incident are always in sight, among the messages
  around them.
- **Whole messages on screen.** A row grows to fit its message: a long one is read at a
  glance, not scrolled sideways.
- **Robust DLT.** A damaged record doesn't swallow the ones after it, and a message an
  application cut into pieces is joined back into one: numbered parts (`1/3: `, `2/3: `, ...)
  and pieces cut at the 1024-byte limit of a logging buffer alike.
- **Non-verbose DLT decoded.** Load the FIBEX of the firmware (a file or a folder of them)
  on the File Info page: non-verbose messages get their AppId, CtxId, level and text, and
  filters and search work on them. The FIBEX is remembered for the log.
- **Many formats.** DLT, Android logcat, kernel log, syslog, web server access logs, CAN
  traces, plain text.
- **Tabs.** Several logs open side by side, each with its own filters, search and anchors.

Written in D with the [Sciter](https://sciter.com) UI framework.

## What It Does

- Opens binary DLT (protocol versions 1 and 2) and text logs: Android logcat, kernel log
  (dmesg), syslog, web server access logs, CAN traces (candump, Vector ASC), plain text. The
  format is detected by the content; see [docs/formats.md](docs/formats.md).
- Opens live streams (File, Open Stream): a TCP server, a local UDP port or a serial port.
  A TCP connection that drops is made again; the tab shows the state of the stream.
- Decodes non-verbose DLT messages by a FIBEX file or a folder of them, loaded for a log on
  its File Info page and read in the background while the log is already shown.
- Filters by rules on any column, including `.dlf` filter files; colors the rows the rules
  mark.
- Searches by text and regular expressions, several queries at once, each in its own color.
- A tab per open log, each with its own filters, search and selection; recent files remember
  their format, FIBEX and filters.
- Table columns arranged per format, light and dark themes, translations.

## Download

The latest release, for macOS (Apple silicon), Linux (x64) and Windows (x64):
[github.com/demyan-davydov/log_tracy/releases/latest](https://github.com/demyan-davydov/log_tracy/releases/latest).

- **macOS**: open the `.dmg` and drag Log Tracy into Applications, then open `sign.command`
  from the disk image once: the program isn't signed by Apple, and macOS won't start it
  otherwise.
- **Linux** (Debian, Ubuntu): `sudo apt install ./LogTracy-<version>-linux-x64.deb`.
- **Windows**: unpack the `.zip` anywhere and run `log_tracy.exe`. The program isn't signed:
  on the first start SmartScreen warns about it, "More info", then "Run anyway".

## Building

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

- [docs/building.md](docs/building.md): building, testing, distributions.
- [docs/formats.md](docs/formats.md): the formats supported and planned.
- [docs/fibex.md](docs/fibex.md): what FIBEX is, how non-verbose DLT is decoded, the options
  considered (Russian).
- [docs/ui-guidelines.md](docs/ui-guidelines.md): visual standards of the interface.
- [docs/performance.md](docs/performance.md): measurements of indexing and table rendering.
- [docs/stories/](docs/stories/): the story of each feature, what was decided and why
  (Russian).
- [docs/experiments/](docs/experiments/): experiments and measurements decisions rest on, such
  as ways of working compared (Russian).
- [docs/backlog.md](docs/backlog.md): what was noticed and left for later (Russian).

## Repository Context

[`.ai/`](.ai/INDEX.md) holds the shared context of the repository, written for developers and
agents alike: how the code is built and where to start a change (`knowledge/`), the rules
every change and review follows (`rules/`), and recurring processes (`workflows/`). Agents
reach it through [AGENTS.md](AGENTS.md); [CLAUDE.md](CLAUDE.md) only imports it for Claude Code.
