# Architecture

## Data Flow

From bytes to the table:

```
ByteSource (log_core/byte_source)          bytes of a log, addressed by offset (FileSource = mmap, grows; StreamSource = a stream spooled to a file;
                                           ArchiveSource = a file of an archive unpacked into a temporary file as it is read)
  └ LogFormat (log_core/log_format)        splits bytes into records, decodes one into a LogMessage,
       │                                   declares the table columns (ColumnInfo)
       ├ DltFormat (formats/dlt/format)    binary DLT; parser in formats/dlt/parser
       └ TextFormat (log_core/text/...)    line-based base: multiline records, record length limit,
            │                              UTF-16 through inEncoding (log_core/text_encoding)
            └ formats/*                    PlainTextFormat (fallback), LogcatFormat, ...
LogIndex (domain/log_index)                offset/filter/search indexes, built on a background thread
LogDocument (domain/log_document)          a log + its main view and search view, operation events
DocumentStore (domain/document_store)      open documents and who holds them, their events by id
AppSession (ui/app_session)                what the calls of the script do: files, tabs
                                           (ui/document_tabs), views, search, filters, settings
                                           (Sciter-free, tested); what detection picks for a file, for the
                                           marks of "Open as": ui/detected_formats (kept while the file stays)
MainWindow (ui/main_window)                Sciter window: xcall bridge to the session
resources/script.js, tabs.js               the window: tabs, placeholder, settings, backend callbacks
resources/document-pane.js                 a panel per document: its parts (view-table: the two tables,
                                           filter-panel, search-bar), attachment-panel (the File Info
                                           page's files) and status-view
LogTableBehavior (ui/log_table_behavior)   the native behavior `log-table`: Sciter's events and drawing for a LogTable
  └ LogTable (ui/log_table/log_table)      a view of a document (DocumentRows) as a painted table of ptable,
                                           its cells by ptable_text, its look by ui/log_table
resources/log-table-view.js                 the log table of a view: the element of the behavior `log-table`, its menus, gestures and clipboard
```

## Packages

A package imports only the packages to its left (unittests may import more, e.g. a format to
build test data):

```
utils  ←  log_core  ←  formats  ←  domain  ←  log_algebra  ←  log_script  ←  mcp  ←  ui  ←  app.d
utils  ←  sciter  ←  ui
sciter-capi  ←  sciter     (a DUB subpackage, the C API of Sciter: imports only druntime and Phobos; only `sciter` imports it)
ptable  ←  ptable_text  ←  ui
```

The engine, `log_core` … `mcp`, is the DUB subpackage `log_tracy:engine` (`engine/source/`), the
utilities it needs `log_tracy:utils` (`utils/source/utils/`): what reads the logs and answers about
them builds and runs without a window (`dub test log_tracy:engine` links neither Sciter nor a
framework of macOS). The utilities only the program uses stay in `source/utils/`, the same package
`utils` (Objective-C, keys of the window, a single instance, state machines and the rest): a module
of `utils` the engine imports lives in `utils/source/utils/`, any other in `source/utils/`, and
`tests/js/engine-boundary.test.mjs` fails an import of the engine that reaches the program (the
program's build has every folder of sources, so it would not). Both subpackages are source libraries
(`targetType "sourceLibrary"`): compiled with the program in one call of ldc2, under the program's
flags, versions and build type, so nothing across the boundary loses inlining. Built alone (its runner of
tests), a subpackage takes the versions of its own `dub.selections.json`: kept in the repository, the
same as the program's (`tests/js/dub-selections.test.mjs`); each has a configuration
`unittest` of its own (unit-threaded's runner of its modules only); `scripts/test.mjs` builds the tests of all of them into
one program instead (configuration `all-tests` of `dub.sdl`, its `main` written by `scripts/utils/all-tests-main.mjs`, the
part of the tests a process runs chosen by `tests/d/test_parts.d`). The engine tells the program
what it needs by callbacks, never by an import: `AgentScans.BusyChanged` (the window keeps the
program at full speed meanwhile, `ui/full_speed`). Its texts for the user are English templates
(`utils/tr_text`), translated by the window where it shows them.

- `ptable/`: a table that draws its rows itself, a package of its own, and `ptable_text/`: the
  text columns of the log table over it; the log table of the application on both is in
  `ui/log_table/`. All of it: `.ai/knowledge/architecture-table.md`.
- `utils/`: what knows nothing of logs and could move to another project as it is: chunked
  array, big blocks on pages of their own that go back to the system once freed (`utils/big_memory`), a set of numbers as intervals (`utils/interval_set`), sorted numbers read by position,
  in buckets of a sorted array or a bitmap (`utils/sorted_numbers`), mapped file, lock guard, background slot, state machines (`utils/fsm`), event buses
  (`utils/event_bus/`), parallel scan, single instance, `tr_text`, a text equal to a word in any case of ASCII (`utils/ascii_text`), regular expressions and texts
  found as they are (`utils/text_regex`: `TextRegex`, `RegexSet`, `PlainText`; the only module that
  uses PCRE2; no `std.regex` outside unittests),
  the portable dialect of expressions (`utils/portable_regex`), substrings by code units for a text too long for the engine (`utils/text_search`),
  the template of a text (`utils/text_template`), UTF-16 and UTF-8 into each other by one rule,
  whatever is broken U+FFFD and a text never refused (`utils/utf`: `utf8Of`/`utf16Of`, `writeUtf8`/`writeUtf16`
  into a buffer as many whole characters as fit, `putUtf16` in pieces, `isUtf8`, `utf8StartLength`, `repairedUtf8`, one character by `encodeUtf8`; the
  record decoder of `LogMessage` and the UTF-16 logs go through it; the cold code and what talks to Sciter
  stay on `std.utf`), a 64-bit hash of a
  stream (`utils/hash64`), actions run later at their time on one thread (`utils/alarms`), counts by group without the GC (`utils/group_table`), keys by their bytes with a number and a count each (`utils/key_table`), steps of time from an origin
  rounded down and saturated (`utils/time_steps`: `stepOf`, `stepStart`, `floorDiv`), a time in
  nanoseconds as ISO 8601 text (`utils/iso_time`: `isoTimeText`, `isoUtcText`, `fractionText`), arithmetic
  of times saturated at the ends of long (`utils/saturated`: the steps, the clock of the record
  sets, the time of a key), a descriptor
  of the process taken for one writer (`utils/stdio_divert`), the type of
  a file by its first bytes or name (`utils/file_type`: the one table, for the window and the agents), a file written whole or not at all, or
  its owner's only besides (`utils/whole_file`), what tells a file changed (`utils/file_stamp`:
  there, size, time written; of any source, a file of an archive or a stream,
  `log_core/stream_address.sourceStamp`), a growing file written anew in place (`utils/rewrite_watch`),
  a floating point number as text without the lock of the C library, with a point in any locale (`utils/fixed_decimal`), a request to a server of this machine and
  its response, whole or event by event (`utils/http_client`), reads and writes of a
  socket that a signal (EINTR) doesn't end and whether its peer closed it (`utils/socket_io`), whether a process runs
  (`utils/process_alive`), a work posted to another thread's queue and waited for, given up
  for good if not started in time (`utils/posted_work`), keys by name (`utils/keys`,
  whatever the system) and their codes of macOS (`utils/mac_keys`), Objective-C calls
  (`utils/objc`), the boundary of callbacks of foreign code (`utils/foreign_callback`), what is
  done with an `Error` where the program can't go on (`utils/fatal`), the
  program's own log (`utils/app_log`), the path of a `file://` URL of Sciter's dialogs
  (`utils/file_url`), a short text made on the stack with numbers in decimal and hex
  and IPv6 addresses (`utils/short_line`), the size of some bytes as people read it, "113.9 MB", over it
  (`utils/byte_size`: MCP and the Payload's labels), standard streams a program started without
  (`utils/std_streams`), a serial port read with a timeout (`utils/serial_port`: 8N1 raw,
  a tty or a COM port), the serial ports there are now (`utils/serial_port_list`: `cu.*` of
  macOS without the system's own, the ttys of Linux with a device, the COM ports of the
  registry of Windows; no names of the devices), a temporary file with no name (`utils/anon_file`), what one thread fires
  to wake another out of `select` or `poll` (`utils/wake_signal`), archives read by zlib and the
  path of a file in one (`utils/archive/`, `architecture-indexing.md`, Archives).
- `log_core/`: what doesn't depend on a format (LogMessage, LogFormat, filters, ByteSource,
  column layout, `transport`, `tcp_transport`, `uart_transport`, `udp_transport` (with `datagram_framer`), `stream_address`, `source_open`, `shared_source`, `stream_source` (a stream spooled to a file), `archive_source` (a file of an archive unpacked as it is read) and `temp_folder` (where their temporary files go), the values of the columns of a record (`column_values`: the one place the
  columns of a record are read as values to show, while a filter and the count for File Info read them by `value_presence`; the log table writes the texts of its cells
  through it, `ui/row_cells`), the key of a record, what records
  are grouped by: `column_key` (the bytes of a key, `KeyBytes`: the values of some columns, or the
  template of the text and the values of the sender, as they are shown, a tag before each value
  and a length before each text, `writeColumnsKey` / `writeMessageKey`; two keys are equal when
  their bytes are, the hash of the bytes only picks a place; `messageText`, the one place that says
  which text of a record is its message, for the key and for the values of its places), the values of a condition as a model writes them:
  `condition_values`, the encodings of text logs, which one and UTF-16 of either byte order to UTF-8 by `utils/utf`: `text_encoding`); `log_core/text/` the base of the text
  formats.
- `formats/`: every format, one module (`formats/logcat.d`) or a package when it has several
  (`formats/dlt/`, `formats/can/`, `formats/syslog/`). `formats/registry.d` lists them.
  `formats/someip/` is not a format: SOME/IP messages as text and their payloads by the
  service descriptions of a FIBEX, for the network traces of DLT and the pcap format; `formats/net/` neither: a captured frame read layer by layer, for
  `formats/pcap/` (`.ai/knowledge/formats.md`, Packet Captures).
  `formats/descriptions.d`, `formats/fibex_xml.d` and `formats/xml_problem.d` are not formats either: the walk over the
  files of descriptions a format decodes by, what its FIBEX readers share, and why an XML file
  (a FIBEX, a `.dlf`) can't be read, in a text to translate (`.ai/knowledge/formats.md`).
  `formats/generator/` is not a format: the test log generator, compiled only for the
  unittests and the `gen_log` tool (`.ai/knowledge/formats.md`, The Log Generator).
- `domain/`: documents, indexes, anchors, the files of an archive a log can be opened of
  (`archive_members`); `Records.columns` (of the format the records were
  given with); stores of records in memory for the tests of readers (`domain/index/test_store`,
  unittests only: a source that grows and may be lost, `RingMemory` of a stream's ring, `storeOf`); the time of a record in a time column
  (`domain/time_column`: `TimeColumn.find` by id or the first Time column, `log_core/column_lookup.firstTimeColumn`, why there is none
  as `NoTimeColumn`); the search
  of records by their time (`domain/time_search.TimeSearch`: in order or not, the first record at
  or past a time; on the axis, the first
  Time column, `axis`: `edgeTime` (of the first or the last record with a time of a run, `Edge`:
  its whole blocks by the summary, the records around them by `timeOf`), and `spanRuns`,
  the runs holding windows of time (`TimeInterval {first, last}`, both of its times in: a window [from, end) is
  kept [from, end - 1]), found by search only by a summary of
  records in order, `TimeRun.sure` where every record has a time; out of order the blocks that
  cross a window; without a summary all to check: no sample trusted), over the time summary
  of the records when it is of the column asked (`Records.timeBlocks`, the times by
  `Records.timeOf`, no decoding), over a sample and decoded records otherwise. What reads
  records by time (the record sets) calls it. `Records.growing` of a lease:
  more records could come after these when it was taken (bytes not split yet, a source not
  complete), taken by `RecordStore.lease` on the holder's thread, which polls the source: the
  one definition of a growing log. Knows formats only through `LogFormat`, `formats/registry` (detecting, choosing and creating a format) and the interfaces a format may add, asked by a cast (`PartedFormat`,
  `TransferringFormat`, both a `MarkedFormat`; `TimedFormat`, and of it `ScanTimedFormat` and `DatedFormat`; `UnfinishedRecordFormat`).
- `log_algebra/`: the engine of the record sets, pure D; `log_script/`: the programs of AI over
  them (QuickJS-NG). Both: `.ai/knowledge/architecture-scripts.md`.
- `mcp/`: the core of the MCP server: sessions, tools, investigations and findings:
  `.ai/knowledge/architecture-mcp.md`.
- `sciter/`: the D wrapper over Sciter (window, application, value, ...); the C API it calls is the DUB subpackage `sciter-capi/` (`log_tracy:sciter-capi`), which knows nothing of the
  program. Only `sciter/` imports `sciter.capi.*`; `ui/` and `app.d` take its types from `sciter.types` and its
  calls from thin functions (`sciter.element`, `sciter.application`) and `SciterWindow` (`setOption`). A test of `tests/js` keeps it so.
- `ui/`: the window and the logic behind it; the Sciter-free part of it is unit-tested.
- `scripts/`: the build script (`build.mjs`: build, test (`--module` for one D module), dist, `gen-log` that builds and runs the test log generator `gen_log.d`, `bench`
  that measures the tree against a ref, its pure part in `bench.mjs`, `pack-libs` (the Sciter
  libraries into their archives of LFS); `--brief` filters the
  output of every step through `build-output-filter.mjs`), `test.mjs` (the tests; `test-parts.mjs` runs the D ones in several processes and checks
  that every one ran, `changed-roots.mjs` tells which packages a change needs, by the files of `changed-files.mjs`), `run.mjs`,
  `check-ai-context.mjs` (the names of `.ai/` the code lost), `backtrace.mjs` (the stacks of
  a running app),
  `app.mjs` (drives a copy of the app through the debug channel), `mcp-smoke.mjs` (the MCP
  adapter over stdio, as a client), `mcp-client.mjs` (`McpClient`: the client of the MCP scripts
  over stdio; `startMcpServer` starts a server with its client), `mcp-eval.mjs` (the test logs of MCP against their answers, the runs of an agent on
  each and their score; its pure part tested by `tests/js/mcp-eval.test.mjs`; `docs/stories/mcp-eval.md`),
  `mcp-recorder.mjs` (a stub server writing down what a client sends), `screenshot.mjs`,
  i18n extraction, benchmarks (`bench_rows.d`, `bench_index.d`, those of the record sets:
  `bench_exact_keys.d`, `bench_group_extract.d`, `bench_time_summary.d`). They run from the project
  root wherever they are called from (`gen-log` runs the generator in the caller's folder:
  the path of a log is the user's). The pure part of `build.mjs` is tested by
  `tests/js/build-script.test.mjs`, the filter of `--brief` by `tests/js/build-output-filter.test.mjs`; CI builds `dist` on macOS, Linux and Windows and starts the
  Windows one (`.github/workflows/build.yml`).

## Script ↔ Backend

- The script asks the backend through `resources/backend.js`, one function per
  `Window.this.xcall(name, ...)`, read in `MainWindow.handleEvent` and done by `AppSession`.
  A new call gets its function there; the script calls nothing else
  (`.ai/workflows/add-backend-call.md`). The calls of the log tables are the exception for now:
  `logTableSetLook`, `logTableMinWidthNames`, `logTableSingleLine`, `logTablePayloadSyntax` and `logTableDateOrder` are done by `LogTables` (`ui/log_table/log_tables`), which the window owns, not the session: they
  hold `ptable`'s column hosts, and the session knows no `ptable`; the window only converts the
  values of Sciter; `systemDateOrder` is answered by the window (`utils/date_order`). `logTableCall` hands a call to the table of that number: `runScript`
  (`ui/log_table_behavior`) converts the values, `dispatch` (`ui/table_script`) does it over the
  table's `TableControl`. The settings of the tables (the wrap of the Payload: `logTableSingleLine` of the script is its opposite, turned over in `ui/main_window`; the syntax highlighting of the Payload: `logTablePayloadSyntax`; the text scale and the
  monospace Payload, inside the look the script makes of CSS, `collectLook`) are the script's, as every setting is: the script tells D, which
  keeps one copy in `LogTables` (`TableSettings`, all but what is inside the look); the session has them only when the settings are written.
- The backend tells the script what changed by `callScript` of a global function
  (`onMainViewChanged(docId, json)`, `onSearchViewChanged`, `onDocumentOpened`, ...). A change
  the script is told of comes as an event of the document's bus (`AttachmentsChanged` gives
  `onAttachmentsChanged`), never by the session polling the document. The
  session only queues those calls; `MainWindow.onIdle()` sends them (`takeScriptCalls`) after
  the document events of the indexing thread were dispatched on the UI thread, never from
  inside an `xcall`. A log table tells the script the same way (`logTableRowChosen`,
  `logTableEvent`, `logTableCopy`, `logTableCopyCut`): its behavior hands the call to
  `TableHooks.tell`, the window queues it (`ui/script_queue`) and `onIdle()` sends it with the
  calls of the session, in a few rounds while the script's answers queue more.
- A modal dialog (`Window.this.modal`) runs a loop of its own inside the one of the window:
  `onIdle()` isn't called till it closes. `platform.showModal` sets a timer meanwhile
  (`resources/modal-processing.js`, the call `processDocuments`): the documents are polled, their
  events delivered and a stream's log trimmed, while what the script is told waits for
  `onIdle()`. The file dialogs of the system run no timer of the script (`docs/backlog.md`).
- The resources are built into the executable (`ui/app_resources`, string imports) and served
  to Sciter at `this://app/<path>` (`SciterWindow.onLoadData`). The one other address it serves:
  `this://attachment/<doc>/<generation>/<file>/<version>`, a picture sent in a log (`<img src>`):
  built by the session into the list of the files (`preview`; the script never makes one), parsed
  by `ui/attachment_url`, read whole by `AppSession.attachmentBytesOfUrl` on the UI thread, no limit
  of size; the window only hands it on. The icons of the program are not built in:
  `resources/app-icons/`, made of its pictures by `scripts/utils/make-icons.mjs`, are taken by `dist`.
- The script's `console.log` goes to the program's log (`appLog` of `utils/app_log`, which never
  throws) as `info [script]: ...` lines (errors as `error [script]: ...`): stdout, next to the
  backend's `writeln`.
- A Windows program run from Explorer has no stdout and stderr (`/SUBSYSTEM:WINDOWS`), a
  launcher elsewhere may close them, and std.stdio throws once a write to one fails. The module
  constructor of `utils/std_streams` points each missing one at the null device (`NUL`,
  `/dev/null`): the log of such a run is dropped (no log file yet: `docs/backlog.md`). It runs
  before the constructor of `sciter/api`, which writes as it loads Sciter, because that module
  imports it: a new module that writes in its constructor imports it too. Each stream is
  checked by its own handle, not by a console: a stream the program was given (a file, the
  pipe of an MCP client) stays. CI starts the Windows distribution as Explorer does and waits
  for its window (`.github/workflows/build.yml`).

## Views and Their Rows

- A view shows its rows while an operation fills it. The contract is `dataVersion` of the
  view models: it changes when the content is replaced (a load, a filter, a search starts, the order of the
  records changes: `OrderReplaced`);
  under one version the content only grows at its end, rows appended in order, none moved, so
  the table keeps its rows, scroll and selection and counts the new ones. The end of an operation keeps
  the version. The script grows a table on any view event of the same version, `ready` too:
  meant for sources that never end (story: `docs/stories/live-results.md`). One exception:
  an anchor adds or takes out the row of its message in place under the same version, while
  the view grows too. The session tells the tables at once (`ViewListener.anchorChanged`: from
  `setAnchor`, or at the dispatch of `AnchorApplied`), before the views shown after it: the table
  reads that row again before it counts the rows the view grew by. The script only asks the numbers
  of the records anew (`onRowMoved`, queued whenever a row came or went). So does the last message when more text comes to it, shown while
  it could still grow (`TextGrown`, `ViewListener.textGrown`): told as the text is read (the table
  reads the row again), and once more after the pass if its row came or went (what became of it in each view is
  `GrownRow`; `ModelChange.Kind.rowCame`, `rowLeft`: the other rows stay picked, a current one that went gives its place to the nearest, which the search table leaves unpicked: `leavesNonePicked`). Both are delivered in their round as `HeadTrimmed`.
  Another exception: the ring of a stream lets rows go from the top
  of the views under the same version (their positions are absolute: the rows left keep theirs).
  The document tells it by `HeadTrimmed`, published before any event that follows the trim (the
  ends of the operations a pass ends with, the events of later passes) and delivered in the round
  of the trim (the document dispatches its events again while a trim, or a text grown, is to tell: in such a round
  the events published in its first dispatch come a round earlier, after it); where each view begins now is read of it (`DocumentView.firstPosition`: a view
  built anew begins at its own first, 0 after a filter or a search, the first record left with
  no filter). The session tells the tables at once (`ViewListener.headTrimmed`, before the views
  shown of the round). The same log opened anew in its tab by the format its first bytes tell is
  told likewise (`ViewListener.reread`, before its views): `DocumentRows` marks the new lists till
  a view has content `ModelChange.keepsFollowing`, so a table that followed its end follows on
  (rule 30 of `.ai/rules/ux.md`); a table's rows are the positions of its view less the first it was told
  (`ViewChangeTracker`), and the rows gone reach `ptable` as `ModelChange.Kind.headGone`: the
  window, the rows picked, the text selected and a press stay with the rows left. So a row of a
  table is valid only at the moment it is told: the script keeps messages, never rows, and asks
  the table for the row of a message when it uses it (`rowOf`; the items of a context menu carry
  the message).

## Foreign Callbacks

- Nothing thrown in D may unwind through the frames of foreign code (Sciter, Cocoa): its state
  is undefined after it, and LDC's exceptions on Windows do unwind through C++ frames. Every
  `extern (C)` function such code calls is `nothrow` and runs its body through `guardCallback`
  (`utils/foreign_callback`): an `Exception` is logged by `appLog` and the callback answers
  its fallback, an `Error` (a bug) is fatal (`utils/fatal`). A new callback does the
  same, with a unittest that it is `nothrow`. What each callback answers on a failure:
  `.ai/knowledge/sciter.md` (Native Side).
- The guard keeps Sciter whole whatever throws; the missing stdout of a Windows program is
  handled before, at start (`utils/std_streams`, above).

## Fatal Errors

- An `Error` (an assert, a range, the memory) thrown while a lock is held may leave it held: D
  doesn't promise the cleanups, and LDC skips them in `nothrow` frames (a `LockGuard`, a
  `synchronized` there). The thread that threw dies or goes on, and the next take of the lock
  hangs the window without a word. Where such an `Error` may come, it is fatal: `dieOn`
  (`utils/fatal`) logs it, the first line without the GC (an `OutOfMemoryError`: then only that
  line), flushes stdout and aborts. It is so in the callbacks of foreign code (above), in a pass of
  `LogIndex` and its end (`runPass`: its mutex), in a work posted to the window's thread
  (`utils/posted_work`: MCP and the debug channel read the documents so), in a work of
  `QueueStoreThread` and in the events of the documents on its thread (`mcp/headless`), and in an
  MCP call once it is answered (`RunningCalls.run`: a `RecordHold` let go on its thread). The one
  way to die on an `Error`: a new place calls `dieOn`, not `abort`. Tests catch it (`fatalsOf`):
  `dieOn` returns there, and the caller goes on as if its work had failed.
- Memory a pass of `LogIndex` can't take for the indexes of the views (the filter, the search, the
  anchors listed) and the order by time (`sortByTime`, the translation of `orderViews`) is fatal the
  same way: the app ends, the reason in its log. Its caller throws `onOutOfMemoryError()` off the
  lock (the types under it, `SortedNumbers`, `RecordOrder`, `bigAlloc` of `utils/big_memory`, say false or
  null; `BigBuffer` throws it, so it is of what runs off the lock only).
  Tests make every allocation of `utils/big_memory` and `SortedNumbers` fail
  (`withAllocationsFailing`).
- The other `BackgroundSlot`s (the works over files sent in a log, the descriptions, the listings
  of archives) hold no lock of the documents and live through an `Error`: they end failed, told
  whatever ended them (a `scope (exit)` or `onFinished`).
- The thread of a stream's spool (`SpoolWriter`) holds no lock either: anything thrown ends the
  stream as a closed transport would, and `logError` (`utils/fatal`, the log of `dieOn` without
  the abort) writes why, last, once the stream is ended.

## Settings and Lifetime

- `settings.json` sits next to the executable and is rewritten on exit, whole and its
  owner's only (`writeWholeOwnerOnly`: it holds the token of the MCP server). Run a copy of
  the binary from another folder to keep the developer's own settings. A value of another type
  costs only itself; a file that can't be read is renamed to `settings.json.broken` (`-2` and on
  after it) before the defaults are written, never written over.
- The distribution is another build type, `dist` (`dub.sdl`): a release with
  `version (Installed)`, whose settings live in the user's folder (`settingsDir` of
  `ui/app_settings`: `~/Library/Application Support/Log Tracy`, `%APPDATA%\Log Tracy`,
  `$XDG_CONFIG_HOME/log_tracy`). Every build of our own, release included, keeps them next
  to itself.
- The MCP server of the window (`McpSettings`: on, port, token): on as the build unless the
  settings say (a debug build on, a release one off; `mcpEnabled`); a server on gets its
  token once (`ensureMcpToken`), kept from then on. Edited in the MCP section of Settings
  (`resources/mcp-settings.js`); the section offers the `--mcp` command of each client
  (`ConnectCommands`: Claude Code, Codex, Gemini CLI, VS Code; `opencode`, the block of `mcp.servers` for
  OpenCode's file, and `json`, the Universal block of `mcpServers` to paste for the rest). HTTP clients are not offered
  for now and the port is not shown (`--mcp` finds it): the HTTP command, the token and the
  port field are gone, while `ConnectCommands.http`, `newMcpToken`, `checkMcpPort`,
  `maskedToken` and `maskedCommand` stay, unused by the UI. `AppSession.setMcpSettings` keeps "on as the build" while that is what was
  chosen and applies them to the running server (`WindowMcpHost.apply`).
- The settings are only marked changed: the next `onIdle()` writes them (`settingsDue`), with
  the script's `getAppState()` merged in. `saveAppState` on closing writes them at once; from
  then on the script is not called any more (its view is being torn down), and what changes
  after that is written on exit (`finish`).
- On macOS Quit (Cmd+Q, the Dock, logging out) closes the window without `closerequest` and
  exits inside the event loop: the application delegate's `applicationShouldTerminate:`
  (`ui/main_menu_loader`) writes the settings first (`MainWindow.terminate`). What must stop
  before the documents close, whichever way the app exits, is a hook of the session
  (`AppSession.setBeforeExit`): `terminate` runs it, `main()` runs it after the event loop
  (`runBeforeExit`, once).
- The window frame is written when the user is done moving or resizing it
  (`replacementend`) and restored by the script (`resources/window-frame.js`): `main.htm`
  sizes the window, not the creation rect.
- A release build runs one copy per `settings.json` (`utils/single_instance`, a lock on
  `settings.lock` next to it): a second one brings the first forward and exits. Debug builds
  run side by side.
- A recent file (`ui/recent_files`) keeps its format choice, its filter sets and quick filters, its search history
  and its anchors (message indexes: restored when the file is opened or retried, dropped when
  it is opened anew otherwise). The list keeps `recentFilesMax` files and the open ones past them
  (not shown): what is remembered of a log lives in its entry alone. A file Log Tracy removes at its exit (a copy of a file
  sent in a log: `McpControl.removedAtExit`) has its entry in a list of the session's own (`AppSession.rememberedIn`), so it is
  neither shown nor saved, and past `recentFilesMax` too; every read or write of what is remembered of one path goes through
  `rememberedIn`, only what is of the shown list itself (stamped, saved, a row removed) takes `settings.recentFiles`. Its
  failed open has no row to be shown under: `unlistedFailure` of `resources/new-tab.js`.
- `main()` (`app.d`) puts the application together: it makes the `DocumentStore` and the
  `AppSession` over it with its factory of documents (`LogDocument`), so `ui/` doesn't create
  documents itself, gives the session to `MainWindow`, and closes the store after the window
  (on macOS Quit the loop never returns: `AppSession.terminate` closes the store then).
- A document lives while someone holds it (`DocumentStore.hold`/`release`; `add` holds it for
  the caller): a tab of the window (`AppSession`: a tab is a holder, `ui/document_tabs` the
  order and the active one), the investigations of the MCP server (`mcp/logs.InvestigationLogs`). A hold is a token (`DocumentHold`), released
  once: a holder releasing its own twice doesn't take another's. The last `release` closes it;
  closing a tab doesn't close a document another still holds. Ids are the store's, the tabs
  know only theirs, and a tab's may change: a document is a file and the format of its records
  (`FormatChange.records`), so a tab that changes that moves to another document under another
  id (`AppSession.reopenAs`, `architecture-indexing.md`), while every other holder keeps the one it has.
  The views, filters, search and anchors of a document are its tab's: another holder only holds
  it, reads records (`Document.leaseRecords`) and the files sent in it
  (`Document.attachments`, `Document.openAttachment`) and asks how far its load has got (`Document.state`: the
  bytes and records loaded, the files sent in it, the end of the load, its error). An AI
  session opens files too, and keeps a tab's document after the tab closed, so a document may have
  no tab. Opening its log gives it the tab (`AppSession.open`, `heldToJoin`, `joinTab`) if it
  may be taken (`DocumentState.mayBeTaken`: not done for, `doneFor`, its tab could only be closed;
  its source not lost, the file may be readable again: a new document reads it) and reads the log as
  asked, the descriptions too, a format detected for an open that detects it again (or has nothing remembered)
  (`domain/format_request`: `FormatRequest.readBy`, the one rule for the window and the agents, over `Document.knownFormat`): its views start from
  where it is (`DocumentUi.joined`: `MainViewJoined`, `SearchViewJoined`, the stream's mark and
  wait from what it told last, `DocumentState.streamWait`, `streamStatus`), the tab shows it as a
  log just opened: the anchors of the file (a stream's are its document's), its filters and no
  search, in one request (`DocumentFilters.take`, `Document.filterAnew`: what a tab before
  filtered and searched goes, a view a cancel or a failure left stopped is built anew, nothing
  is built again where there was nothing and is nothing; the boxes are marked applied then). In another format a document of its own is read beside it, over
  its bytes where they can't be had again (`Document.reopenedOver`: a stream is not connected
  again), by its path otherwise; the agent's stays as it is. A document opened anew as it asked
  (`ReopenWanted`) with no tab gets no `DocumentUi`. An agent's `openLog(path[, format])` takes the
  document the store has of that file read as asked (a tab's too, shared or not: a file is no state of the
  app; `InvestigationLogs.takeStored`, by the same `FormatRequest.readBy`: detection asked takes one whose
  format was detected, a format picked one of that id), only one that may be taken (`DocumentState.mayBeTaken`,
  the window's rule too: never one done for or lost; MCP has no Retry, a missing file is "no file"): an
  optimization, the program sees the log it asked for. Its investigation holds it until it is closed, as a tab taken by
  its id while the user shares the tabs. `log.loading()` is `DocumentState.loadGoesOn` (`LogWaits.loading`): false
  for a log lost or failed while loading, which loads no further; `waitLoaded()` refuses such a log at once.
  What an answer says of a log judges by the same: `mcp/log_texts` `whyEnded` is the one text of why no more will load,
  `putLoadState` the short data (`loading`, or `status` lost or failed); `!loaded` alone is no sign of a load that goes
  on, nor `expectsMore` of a stream that does (`DocumentState.streamGoesOn`). A file still sending in a log lost or
  failed is `incomplete` (`LogDocument.attachments`), and the files of a lost one keep the names and types read before
  (`keepWhatWasRead` of `domain/attachments`): its records may read as zeros.
  The store is of the UI thread: `add`, `hold`, `release` (its `destroy` cancels and joins the
  indexing), `doc` are called there, so a holder on another thread (the MCP core) hands its
  calls over to it. Its events are pumped by the window's idle loop
  (`AppSession.dispatchEvents`); a subscriber may release documents meanwhile. A holder keeps
  the id, not the `Document`: a Retry replaces the object for every holder, and takes
  `doc(id)` each time. A Retry numbers the records anew: `DocumentStore.generation(id)` is one
  more after each `replace`, so a holder that keeps numbers of records compares it with the
  one they were taken in. A document may decode its records by another format of the same
  records (`Document.loadDescriptions`: a FIBEX loaded or dropped, read in the background,
  the last request winning): the numbers, the anchors and the generation stay, the values
  change; `FormatReplaced` tells any change of the choice, and a guess confirmed by the first bytes (`decodedAnew`: the records decoded
  anew; false for a document that can't be read, or descriptions dropped that weren't
  taken), and the filter and the search are built again (a request of its own,
  `LogDocument._pendingFormat`, given to the index once no pass runs). `DescriptionsChanged`
  tells a read started, failed or taken (`Document.descriptions`). The session writes the
  choice to what is remembered of the file (`rememberedIn`) on `FormatReplaced` and tells the File Info page on both
  (`onFileInfoChanged`). What a holder computed from the values (AppId, text) is stale
  then. A holder keeps what it needs of the format (`DocumentFilters`: its columns), not the
  format.
- Environment variables for trying things, read in `main()` (`newSession` of `app.d`) and
  passed to the session and the window: `OPEN_AT_START` (logs opened at start, `backend.startFiles()`), `UI_PLATFORM`,
  `PSEUDO_LOCALE`, `SCITER_DEBUG_MODE` (the debug mode of Sciter, for its inspector). The table of them: `docs/building.md`, "Environment variables for
  development"; a new one goes there.
- The debug channel (only a build with `--debug-channel`, version `DebugChannel`, debug or release; `SCITER_DEBUG_PORT`): `ui/debug_channel` is a TCP
  server on 127.0.0.1 that runs the requests of `ui/debug_protocol` (JavaScript to evaluate,
  `resources/debug-eval.js` making its value plain JSON; a render of the window into a PNG,
  and of each open popup into a PNG beside it; the mouse moved and keys pressed as events of
  the system) on the window's thread (waited for by `utils/posted_work`: a request the
  window didn't start in time never runs) through `postToWindowThread`, `evalInWindow`,
  `sendMouseMove` and `sendKeyPress` (`sciter/window`: `SciterPostCallback`, `SciterEval`,
  `NSEvent` on macOS with the codes of `utils/mac_keys`). The parsing of every request (a
  key's name by `utils/keys`), the order of the events handed (`sendInput`) and the response
  lines are in `ui/debug_protocol` only: `debug-eval.js` gives the value or what was thrown,
  not a line of the protocol; the channel only runs things on the window's thread.
  Kept apart on purpose: `main()` starts and stops it, nothing else knows of it; a new command
  is a request kind of the protocol, not a hook in the window or the session: a member of
  `RequestKind` with its parsing, script and response in `ui/debug_protocol`, and its case of
  the `final switch` of `Server.answer` in `ui/debug_channel` (the compiler asks for it). Its
  client is `scripts/utils/app.mjs`.
- MCP over stdio (`log_tracy --mcp`, `docs/mcp-debug.md`): `runMcpRelay` (to the window
  running, release builds too) and `runMcpHeadless` (`--mcp --headless`, debug builds only)
  of `app.d`; `main()` calls them first, before Sciter is loaded (`loadSciter` is on the
  window's path: the modes need neither the library nor its output). `protocolOutput` points
  descriptor 1 at stderr and keeps a copy for the protocol (`utils/stdio_divert.divert`): the
  protocol writes only to that copy, whatever else writes to stdout goes to the log. Then
  `mcp/relay.relay` or `mcp/headless.serveHeadless` over stdin and the copy.
  `scripts/utils/mcp-smoke.mjs` checks the one without a window as a client would.

## Indexing, Threads and Archives

The index of a document, its thread and task pool, streams, reload, archives:
`.ai/knowledge/architecture-indexing.md`.

## If You Need X, Start Here (backend)

- Opening a file, tabs, views, search, settings as the script sees them: `ui/app_session`
- The xcall dispatch: `ui/main_window`; the columns as JSON: `ui/columns_json`; the records summed up for File Info, with the choice of the values told by name: `ui/log_statistics_json`; the
  value of each column of a record by its kind, for any reader: `log_core/column_values`
- Columns of the table for a document: `ui/table_columns`, `log_core/column_layout`
- The log table: the core `ptable` (`Table`, `ColumnHost`), text columns `ptable_text`, the log's
  model, columns and look `ui/log_table/`, Sciter `ui/log_table_behavior` and `ui/sciter_table/`,
  the script's calls `ui/table_script` (`architecture-table.md`, `docs/stories/painted-table.md`)
- Settings model, recent files and recent folders (a list apart, filled by `AppSession.rememberOpened`): `ui/app_settings`,
  `ui/recent_files`, `ui/recent_folders`
- The queries pinned for the logs of a kind: `ui/pinned_searches` (`AppSettings.pinnedSearches`, by `layoutKey` as the
  column layouts; `AppSession.setSearchPinned`, `searchHistoryJson`), apart from the history of a file, which lives in its
  `RecentFile` and doesn't count them in its limit (`withSearch`). A key no format gives now is kept.
  Pinned and unpinned only while the format and its columns are told for good (`KnownFormat.forGood`)
- Filter panel commands: `ui/filter_commands`; the sets, what the view shows of them and a cancel goes back to: `ui/viewed_filters`; the filters set by a control (the levels hidden, the values of a column hidden or the only ones shown): `ui/quick_filters`; search chips: `ui/search_chips`
- The menu: `ui/app_menu` (model), `ui/main_menu_loader` (native macOS)
- Indexes and background work: `domain/log_index`, `domain/index/`, `utils/background_slot`,
  `utils/parallel_scan` (`architecture-indexing.md`)
- A document and its views, anchors: `domain/log_document`, `domain/document`,
  `domain/anchors`; the progress of its operations from the positions of the index:
  `domain/operation_progress` (`architecture-indexing.md`)
- Formats and detection: `formats/registry` (see `.ai/knowledge/formats.md`)
- Archives (`architecture-indexing.md`): reading them `utils/archive/`, a file of one as a source `log_core/archive_source`,
  their logs `domain/archive_members`, their listing for the window `ui/archive_listings`
- Record sets and the programs of AI over them: `log_algebra/`, `log_script/`
  (`architecture-scripts.md`)
- The MCP server, its tools, investigations and findings: `mcp/`; in the window `ui/mcp_window`,
  `ui/mcp_control`, `ui/mcp_json` (its JSON), `resources/mcp-page.js`, `resources/mcp-settings.js` (`architecture-mcp.md`)
- Files sent in a log (the file transfer of DLT; `AttachmentJob`: `architecture-indexing.md`):
  `formats/dlt/file_transfer`,
  `domain/index/transfers` (the catalog), `domain/attachments`, `AppSession.attachmentsJson`,
  the save `ui/attachment_save` (`AppSession.startSaveAttachment`), the type of a file by its first
  packet `utils/file_type` (it knows nothing of logs), its text for the DOM `ui/attachment_text`
  (decoded), read in the background by `ui/attachment_text_read` (`AppSession.startAttachmentText`), every text of a log for the DOM `ui/dom_text` (cleaned as the table's text:
  `ptable_text/safetext`); in the script
  `resources/attachment-list.js` and `resources/attachment-panel.js` (File Info). For a program of MCP:
  `log_script/script_attachments` (`AttachmentHost`), `mcp/tools/script_logs` (`ScriptLogs` the host),
  `domain/attachment_kind` (the kind and the format of a file by its first bytes), `InvestigationLogs.openAttachedLog`
  and `mcp/attachment_files` (a file opened as a log, written to the temp folder)
- Backend texts for the user: `utils/tr_text`, `ui/translations` (see `.ai/knowledge/i18n.md`)
- Looking inside the running app (builds with `--debug-channel`): `ui/debug_channel`, `ui/debug_protocol`,
  `resources/debug-eval.js`, the client `scripts/utils/app.mjs` (`.ai/workflows/preview-ui.md`)
