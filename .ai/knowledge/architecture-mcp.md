# The MCP Server

Part of `.ai/knowledge/architecture.md` (the overview: data flow, packages, where to look). Here: `mcp`.

Kept elsewhere and binding here: the shape and names of what a program and a tool answer, the
answers of `run_script` and how an interval is written (`architecture-scripts.md`); leases of the
records and the pools of the readers (`architecture-indexing.md`, Indexing and Threads); opening a
log of an archive (`architecture-indexing.md`, Archives).

- `mcp/`: the core of the MCP server (`docs/stories/mcp.md`): a session over a stream of
  JSON-RPC messages (`mcp/session`, which writes what a tool (`mcp/tool`: `Tool`, `ToolResult`, `CallContext`, no protocol) answers;
  who calls is `mcp/caller`, a refusal `mcp/tool_error`, which the stores throw too; `mcp/json_rpc`: what it writes is valid UTF-8, a half of a
  surrogate pair of a program string as U+FFFD) that knows no transport and speaks both eras of the protocol (a
  session agreed by `initialize`, or a request of revision 2026-07-28 served alone: its version, client and
  capabilities in `_meta`, read and checked by `mcp/request_meta`, which also names the headers of HTTP such a request
  carries, writes the answer to server/discover and marks the results; `docs/stories/mcp-stateless.md`; a session is a
  channel and owns its calls and their tasks alone, never the work: a legacy client has a session of its own, while
  every request of 2026-07-28 of a transport goes to one session shared by those clients (over HTTP
  `mcp/http_stateless`; over stdio the one session of the process, both eras), which owns their calls and tasks; the
  investigations, their logs and fields, their results, the findings and the journal are the server's, shared by every client, below), and its tools
  (`mcp/tools/` holds the modules of the tools and of what only tools use: `run_script` with `script_logs`,
  `log_waits`, `script_answer`, `script_answer_kinds`, `script_answer_structure`, `record_text`; `script_reference`, the
  reference of the API of programs apart from the description of run_script, which clients cut past 2048 bytes
  (`describe_script_api`: the TypeScript declarations of the names asked, a file of `engine/source/mcp/texts/api/` a
  name; its list of names the one place they are named: a method added to a class of `log_script` is written in the
  text of its object, held by the test «apiReference: the text of each object names every method of its class» of
  `run_script`); `tab_tools` with
  `tab_words`; `investigation_tools`; `finding_tools`; `result_tools`; `record_range` and `arguments` of several tools; the transport, the session, the server, the stores the window or the
  server use too (findings, investigations, their results, logs) and what they share with the tools stay in `mcp/`;
  the logs are opened and read by the programs of `run_script` alone, held for the investigation of the run
  (`InvestigationLogs`: each log with the investigations that hold it, let go once the investigation is closed and no run of it goes on,
  `InvestigationLogs.release`, or one log of an open investigation by `close_log`, `InvestigationLogs.releaseOne`; both called by
  `Investigations` alone); `mcp/log_texts` writes all the tools say of a log (its summary, how far it loaded, records gone, read anew, a file sent in a log, why an id is no log any more: `pastText`; `InvestigationLogs` and
  `UserTabs` import it, not the other way), `mcp/tools/tab_tools` the tool `list_tabs` (a tab sorted by time says so: `sortedByTime`); the files sent in a log are
  a program's (`log.attachments()`, `log.openAttachment(id)`: `log_script/script_attachments` through its
  `AttachmentHost`, `ScriptLogs` in `mcp`): listed by `Document.attachments` of a log of the server only, their
  first bytes read through `Document.openAttachment` (`InvestigationLogs.openAttachments`: a hold of the log from the start
  of each file, closed once read) for their kind (`domain/attachment_kind`: the type of `utils/file_type` in English, an archive by it
  too, one file compressed by gzip none: `utils/archive` reads it, a log by
  `formats/registry.detectStructuredFormat`); one opened as a log
  (`InvestigationLogs.openAttachedLog`: the third way an investigation takes a log, beside `open` and `take`) is written by
  `mcp/attachment_files` (a folder of the process and the owner of the server under a root of the user's alone in the temp
  folder, `ownRoot`: 0700, the files 0600, by `utils/whole_file`; the folders of processes gone swept at a start)
  and opened as a file is, the log knowing where it came from (`AttachedFrom`, the key of one log per file of a
  reading of its parent and a format, until more packets of the file come: then it is written and opened anew; named by `attachedText`, not its file, in every text and the status; the
  zones an answer says are kept name it by `LogInfo.fileKey` instead, by the path of its log: a zone is of the file, not of a log open);
  its copy goes with it, unless the store has another document of the file then (a tab shows it) or a finding names it
  (`Findings.namesFile`), by either spelling of its path (`AttachmentFiles.spellings`: the temp folder of macOS is behind a link);
  asked once, by the closer on the store's thread, outside the lock of the logs. So a finding leads to it after its investigation is closed and over a
  restart of the server. Nothing else removes one copy: `remove_finding` removes no file (a finding keeps only a path, which
  may be the user's own log), nor does the close of a tab. What is left the owner of the findings removes at its end
  (`AttachmentFiles.removeAll`: `WindowMcpHost.stop`, a server running or not; `mcp/headless`);
  `mcp/findings`
  (the notes of the model: `Findings` of the server, `LogServer.findings`, shared by its clients and kept by
  `WindowMcpHost` over a restart of the server, its lock a leaf; a finding keeps its
  `FindingLog`: path, `FormatChoice`, generation and the `FileStamp` of the file when the
  server opened it or found it read anew (a tab still showing that generation is gone to whatever the file is now), so it leads to that reading after the log is let go, and the name of the investigation the model
  gave; its id is the number the user sees, "5.", and names to the model (`Findings.get`); in memory only, the ids
  start again with Log Tracy; its tools, `mcp/tools/finding_tools`: `add_finding` reads the records and checks the
  investigation as it adds one, `list_findings` with `id` gives that one, `remove_finding` removes one by its id),
  `mcp/investigation_results`
  (what an investigation came to, as the model says it: `InvestigationResults` of the server, `LogServer.results`, one a
  name, a later one in its place, kept as the findings are and so past the close of the investigation; `wentOn`, a
  program started or an investigation made again under the name since, is marked in the result by
  `Investigations.onWork` (`markWentOn`), as the investigation may be gone; the result keeps the goal too, that of the
  investigation made last under the name (the same call rewrites it): by it a result is replaced and shown once the
  server remembers the investigation no more; its tool, `mcp/tools/result_tools`, checks the form alone,
  every fault in one refusal, and writes what `list_investigations`, `create_investigation` and `close_investigation`
  say of a result; the page of the window has a JSON of its own, `resultsJson` of `ui/mcp_json`, so what the model reads
  changes apart from it; `docs/stories/investigation-result.md`),
  `mcp/tools/run_script`
  (`run_script`: a program of `log_script` run while the call waits, under `ScriptSettings` of
  `LogServer`; it is admitted as a run of the agent scans from the start of the program to its answer, its
  scans taking turns by portions, its time counted from its admission; no job, no progress), with `mcp/tools/script_logs` (`ScriptLogs`:
  the `LogOpener` and `LogDescriber` of its evaluation over `InvestigationLogs.lease` /
  `describe`; what a program opens (`openPath`, `maxOpenedByProgram`, the logs named in every
  answer by `noteOpened`) and waits for (`wait`: lets its leases go, so the run holds nothing of a
  stream meanwhile, then `mcp/tools/log_waits.LogWaits` polls `InvestigationLogs.info`, one wait of a log a poll at most; up to
  `AgentScans.maxWaiting` waiting runs leave their places among the admitted to others and go on at once after, so
  for a while that many more run, `AgentScans.waiting`); the errors of the logs of the server told
  from their types, `NoSuchLog` and `StoreRefused`, never from their text; a lease of its own per log
  for the answer (a log not read again after a wait is leased for it by `leaseAgain`, its range of the
  answer still what the program computed over; what names records of a log closed or read anew meanwhile (a set, a
  record, spans, a table of sets) is `logClosed`, `mcp/tools/script_answer_kinds`; one read again that grew meanwhile is said up to where it was read
  first, `beforeWaitTo`); `yields`: the ring of a stream read needs its room back, asked by the stop of
  the run from any thread, read without a lock from a snapshot of the leases `open` publishes;
  a log still loading, or whose load ended before its end, is read as far as it is loaded, `whileLoading` (the answer says so, of an error too: `mark`
  by `RunEnd`; a field saved of it is said, `noteSaving`); each log read by the
  zone the program gave its file, else the one its investigation did, `mcp/log_zones` (`LogZones`, one per investigation, by `LogInfo.fileKey`: the path, of a file sent in a log its number and the key of that log;
  nothing keeps it past the investigation and the window doesn't see it: an AI changes nothing of the
  app); the zones a program gives are its run's (`GivenZones`, `ScriptLogs.givenZones`) until `run_script` saves
  them with the fields, without the versions of the fields read when it wrote none) and
  `mcp/tools/script_answer`
  (what was returned or the error as text and data, a structure as an outline and `parts`, within
  one budget of characters (`answerBudget`, of the text or of the data as JSON, the longer: Claude Code gives the
  model the JSON, and one past 50,000 characters it writes to a file), the caveats as notes once; written before the evaluation is closed: a
  set is read from the leases; the records each log was computed over, `ScriptLogs.mark`); what the programs of a server keep between calls
  (of every client) are its investigations, `mcp/investigations` (`Investigations`: an investigation of a question, its name, goal and zones;
  a run holds it from `begin`, after its admission, to `end`, out of the queue of the scans; closed, its name is free
  and its logs let go (the delegate `ReleaseLogs`, outside its lock: it may wait for the store's thread) once its last
  run ends; it alone closes an investigation; one log of an investigation (`closeLog`, the delegate `ReleaseLog`) is let go the same way:
  now, or as the last run ends, unless the investigation takes it again meanwhile: `InvestigationLogs.onTaken` → `taken`), and
  their fields (`Investigations.fields`), `mcp/investigation_fields` (`InvestigationFields`: the fields of all investigations of the server by `InvestigationId` and name, each
  with a version, its lock a leaf; one number and weight limit for all, none dropped to make room; a value
  packed (`ScriptResult.packed`, cheap) and weighed so before its values of the engine are copied; a set kept
  compacted (`log_algebra/value.compacted`, `bytesOf`, `logsOf`: the engine says what a value weighs and which
  logs it is of), a set that may gain records with its query too (`ScriptResult.follows`, its weight
  `bytesOfTree`); it knows no log: a set or a record is judged when read). `run_script` takes a `investigation`; its
  `InvestigationReads` read the fields for the program and note the versions it saw; once its answer is built without an
  error, what the program wrote and the zones it gave are saved at once by `InvestigationFields.commit` (versions the same,
  the investigation not closed, the limit kept) or none (`mcp/tools/script_answer.noteSaving` says which; `noteRest` how to read
  the rest of a field returned as it is). `create_investigation`, `list_investigations` (stale by `logsOf`: a set, a record or a
  table of sets of a log closed or read anew), `close_investigation` and `close_log` are `mcp/tools/investigation_tools`; records named in answers,
  `mcp/tools/record_range` (`recordsText` writes a slice of records as `[#from, #to)`, `rangesData` intervals as
  `[[from, to], ...]`); arguments read by `mcp/tools/arguments` (a path of the model too: `resolvePath`), a
  record written as a line of text by `mcp/tools/record_text` over `log_core/column_values`, times
  written by `mcp/time_text` (a time of the axis as UTC for the answers of
  `run_script` is `utils/iso_time.isoUtcText`, which `Time.toJSON` of a program calls too, and an
  absolute time of `timeText` is written by `utils/iso_time` as well: one writer, so the model reads one time one way; the rules, markers and search of a tab of the user
  told in words by `mcp/tools/tab_words`: `rulesText`, `markersText`, `chipsText`, a program filtering as the tab does
  with its own `where`); the state of the app
  the user shares (`mcp/app_state.AppState`: the tabs of the window, their filters, search and
  records selected, given by the window, read on the store's thread only while shared, by `mcp/user_tabs`
  (`UserTabs`, `InvestigationLogs.userTabs`: the list, rules, selection and anchors of a tab, the ids shown as tabs written to the history of the ids;
  what both tell of a log, `LogInfo`, `NoSuchLog`, `NotShared`, in `mcp/log_info`; the selection of the table the user
  chose a row in last, `LogTables.chosen`):
  a tab's id is a log of `InvestigationLogs`, the same document, taken by a program (`openLogById`) only while shared and then its
  investigation's till the investigation is closed; findings look at a tab without taking it
  (`InvestigationLogs.look`); the files sent in a log are read of a log of the server only. Sharing tells the model what the user has open, not which documents an investigation may keep:
  sharing off, a tab closed or moved to another format lets no log of an investigation go. Why an id is no log (let go
  with its investigation, or a tab `list_tabs` showed that is a tab no more) is what happened to it last
  (`mcp/id_history.IdHistory`: one object of `InvestigationLogs` and `UserTabs`, both write it, the last thing written
  wins; `InvestigationLogs` reads the tabs, never the other way), and `NoSuchLog` says so; the store's thread of the server,
  `mcp/store_access.StoreAccess`, is shared by both too: a work run there for a call, a refusal `StoreRefused`); what their tests
  share in `mcp/tool_testing`). An answer is a text and the same as data; a client may give
  the model the data alone (Claude Code does), so what the text says besides its rows is in
  the `notes` of the data too: a tool builds its answer with `notedResult` (head, rows,
  tail), a line added later goes through `addNote` (`mcp/tool`). A session sends through
  a `MessageSink`, which is told the request a message belongs to: a transport with a channel
  per request uses it. Two transports, both adapters outside the core: lines of JSON
  (`mcp/line_connection`, stdio) and Streamable HTTP (`mcp/http_transport.StreamableHttp`,
  no socket of its own: requests read by `utils/http_message`, served by `utils/http_server`
  on 127.0.0.1, session ids from `utils/secure_random`; every request carries the token of
  the server, `Authorization: Bearer`, compared by `utils/secure_random.sameSecret`, else
  401; a session without requests for an hour is ended by `endIdle`; a session of the transport, between its MCP
  session and the POSTs waiting for their answers, is `mcp/http_session.HttpSession` (why it ended: `SessionEnd`); a request of revision
  2026-07-28 carries no session: `mcp/http_stateless.StatelessRequests` serves them all in one session, each under
  an id of its own given back in its answer, and checks its headers against what it says; its connection closed by
  the client cancels it, seen through `HttpReply.clientGone`, `utils/socket_io.peerClosed`). `mcp/server`
  (`McpServer`) is the HTTP server over a store it doesn't own: the transport, the listener,
  the thread that ends idle sessions; its owner finishes the agent scans, stops the store's
  thread and closes the documents after `stop`. `mcp/endpoint_file`: the file a window
  serving MCP writes next to its settings (pid, port, token, owner only) for `--mcp` of the
  same folder; a file of a process gone counts as none. `mcp/relay`: `log_tracy --mcp`
  with a window running relays the lines of stdio to its HTTP server (`utils/http_client`):
  `initialize` alone first, notifications in order, each request in a POST of its own; 404 or
  401 ends it (exit code 1); a request of 2026-07-28 goes apart without a session, its cancel (or the end of the
  input) closing its connection (`httpCall`'s abort), the window looked for anew when it is gone or refuses the token, the relay
  going on; `--mcp --headless` is the stdio server without a window.
  `readLines` (`mcp/line_connection`) reads the descriptor itself and reads again on EINTR:
  the GC of macOS suspending a thread ends its blocking read so, and the reading of the C
  library lost the input. `mcp/headless` runs either without a window
  (`serveHeadless`, `serveHttp` over `McpServer`) on one loop of the store's thread. A call of a tool runs apart (its
  own thread by default) and sends its answer from there: the session goes on reading, so
  a cancel of the client reaches it (`CallContext.cancelled`). The life of the calls is
  `mcp/running_calls.RunningCalls` (made by the owner of the session and given to `McpSession`): one registry of the
  calls running, the fate of each (`CallFate`: answering its request, cancelled, a task, its task cancelled,
  answered; each change one compare-and-swap), `end` (cancel all, wait), `keepsWork`; the session makes and marks
  the answers (`CallResponder`; a task by `request_meta.markTask`), a message to a request (progress) goes only while
  its call still answers it (`Call.whileAnswering`). A call of a client that takes
  tasks of MCP (the extension io.modelcontextprotocol/tasks of revision 2026-07-28 in its `_meta`, a request
  without a session) of a tool that may become one (`Tool.taskLimit`: run_script, its turn and program) and that
  gives no answer within `TaskSettings.answerWithin` becomes a task: its request is answered by the task at once,
  the id of the request is free again (notifications/cancelled doesn't reach a task), its answer goes to
  `mcp/mcp_tasks.McpTasks` (the records of the tasks alone, no thread, its clocks parameters; an unguessable id;
  a result kept `TaskSettings.keep` after the call ends, at most `maxEnded`), asked for by tasks/get, cancelled by
  tasks/cancel. The time of a call is given by `utils/alarms` (one thread for the calls of a session, made by
  the first; a test runs the alarms itself). A task has no progress: its `statusMessage` tells how long it runs.
  The tasks are those of an MCP session (the stateless requests: the one session of the server): ending it (idle, the
  server) ends them and forgets them (`McpTasks.forgetAll`); a result so let go unfetched before its time, or evicted
  past `maxEnded`, is told the journal (`CallObserver.taskDropped`). An HTTP session is not idle
  while its MCP session keeps work (`Served.keepsWork`: a call running, a result kept). The logs of the server
  (`mcp/logs.InvestigationLogs`, thread-safe, with what a tool says of a log loading or read anew, of a
  stream going on (`DocumentState.streamGoesOn`) and of its records gone (`markGone`): a tool reads from `Records.first`)
  are held in the `DocumentStore` through a `StoreThread`: only holding and short reads of a
  document run on the store's thread; `run` (`mcp/store_thread`) either runs the work or
  throws `StoreUnavailable` and never runs it (`StoreStopping`: it stops and closes the
  documents itself; `QueueStoreThread` without a window, `DirectStoreThread` for tests only).
  A hold the server lets go for good is tried by `run` first (a wait up to its budget), then left to `later`; out of
  the lock of the logs (`closerOf`: the calls of every client would wait for it).
  In the window (`ui/mcp_window`, the only module of `ui` that knows the server itself, its threads and sessions) the store's
  thread is the window's: `WindowStoreThread` posts a work to its event loop
  (`postToWindowThread`, waited for by `utils/posted_work`), runs one of the window's thread at
  once, refuses others at once once stopped. `WindowMcp` runs the `McpServer` over the
  window's `DocumentStore` (a log an agent holds without a tab gets the tab when the user opens it:
  `AppSession.open`, `findBySourcePath(path, accept)`) and writes the endpoint file. The user sees no session, only the
  work of the server: the journal of the calls, the logs held, the findings and the results of the investigations (`SharedWork.journal`,
  `SharedWork.heldLogs` (`mcp/logs.HeldLog`) with the investigations that hold each, `LogServer.findings`, `LogServer.results`, one subscriber each,
  `WindowMcpHost`), the journal kept up to date by `LogSession` from the threads of its calls: `RunningCalls` tells a `CallObserver` of each call, by
  the call's own number, on the call's thread (started before the tool runs, with its client, `clientText`; became a
  task of MCP, maybe twice, always before it ended; ended done, failed or cancelled; its task's result fetched, once,
  told by `McpTasks.get` out of its lock; its result let go unfetched, once, by `McpTasks` out of its lock). The journal is `mcp/work_journal.WorkJournal` of the server (its leaf lock,
  the clients with the time of their last call for the page) over `mcp/call_journal.CallJournal` (a new one each start
  of a server; the last 800 to 1000 calls of every client: past 1000 the oldest go at once, down to 800, so the window
  lays out its top anew once in 200 calls; a call that became a task waits for its client till `keptUntil`, then
  is fetched, or dropped before it; each change gives the journal a revision of the process, `WorkJournal.revision`:
  the page asks for the journal, megabytes with its code, only when that changed; where the script of a failed run_script failed
  is `CallEntry.errorPlace`, read by `LogSession.callEnded` from the answer with `mcp/tools/script_answer.errorPlaceOf` (the reader of what `errorAnswer`
  writes: one place, tested together), the journal keeps it of a failed call only; the arguments as a short line by
  `argumentsText`; the investigation of run_script a call is of apart, `callArguments`, by the argument its
  `Tool.investigationArgument` names, the code it ran apart, up to `maxCode` (16 KB, cut past it), by `Tool.codeArgument` (the script of run_script,
  shown under its row), and what a call answered without an error did to it, `Tool.investigationStep`:
  `LogSession`'s observer reads them from its tools, `McpSession` only keeps them). The same observer tells
  `mcp/investigation_costs.InvestigationCosts` of `SharedWork` (`SharedWork.costs`, its leaf lock) of each call of an
  investigation: the characters the model wrote and read (`mcp/call_size`: the arguments as JSON, the texts of the
  content of the result, told at `callEnded`; none of a call cancelled), counted to the investigation open as it
  started by its `InvestigationId` (`Investigations.openId`; of `create_investigation`, as it ended): from the start of
  its first call to the end of its latest and the time while any of its calls ran (calls together counted once). A closed one is found by `ClosedName.id`; the
  window gives them with the investigations (`McpInvestigations.costs`, `totals` of `pageJson`), the page shows them with an estimate of tokens
  (`investigationCost`). An investigation the user closes is
  closed by `McpServer.closeInvestigation` on a thread of its own. The window reads only the work of the server, never
  a session: its locks may be held while it waits for the window's thread. A change only marks a flag (`takeChanged`); the
  session's idle round turns it into `onMcpChanged` of the script. `WindowMcpHost` owns it for
  the window's life: made once by `app.d`, given to the session as `ui/mcp_control.McpControl`
  (values, never JSON: the session reads types of the window alone and hands the records of the core, `CallEntry`,
  `InvestigationResult`, `InvestigationInfo`…, on to `ui/mcp_json` as they are, which writes the data of the page and
  of Settings as JSON and is tested without a server), it starts, restarts or stops it as the settings saved
  say (`apply`: a restart only for on/off, port, token; the agent pool goes to
  `AgentScans.reconfigure`, the next scan runs as it says), tells its state, checks a port,
  gives the commands that connect a client (`commandsFor`, made by `ui/connect_commands`), shares the tabs as the user
  allows (`share`: its `AppState` over `McpTabs` of the session, `AppSession.sharedTabs`; the
  records selected asked of the log tables, `LogTables.pickedIn`: `tabs(n)` with the first n intervals of each
  tab for `list_tabs`, `tabs(0)` to find a tab by its log (no table asked), `selection(log, max)` the
  first `max` intervals of one tab, the rows of those walked only), writes the endpoint file of a
  server turned off (`Endpoint.off`: `--mcp` says so). Its `stop` is the session's exit hook
  (`setBeforeExit`), whether a server runs or not: executor refusing → server → agent scans →
  endpoint file, then the tabs and the store close.
  The store's thread calls nothing of `InvestigationLogs` but `closeAll` after `refuse`: a call holds
  its lock while it waits for the store, but for the logs it lets go. A program waits for the turn of `mcp/agent_scans.AgentScans`, a pool apart from
  the window's (its threads and priority from `AgentPool`, the `mcp` section of
  the settings: half the cores, the lowest priority by default; it tells when it is busy, `AgentScans.BusyChanged`, and
  the window keeps the program at full speed meanwhile if the settings say, `ui/full_speed`: App Nap of macOS, power
  throttling of Windows), the scans of every
  run taking turns a portion (about 50 ms) at a time, in the order they asked, at most 4 runs
  admitted at once (`maxRuns`; up to 2 more while runs wait for a log: `AgentScans.maxWaiting`, above): its program is
  a run of its own, its call waiting; a scan of a run takes a turn per portion, so a short question doesn't wait for a
  long scan. A call goes on past its request only as a task of MCP, for a client that takes them (above); for any
  other, what does not end in the call's time answers an error.

  `mcp/shared_work.SharedWork` is what the sessions of one start of a server share (docs/stories/mcp-stateless.md,
  stage 5): it makes the parts (`StoreAccess`, `IdHistory`, `UserTabs`, then `InvestigationLogs` given them, then
  `Investigations` given `InvestigationLogs.release` and `releaseOne`, its `onWork` the `markWentOn` of the results); `runStore` (headless) and `WindowMcp.start`
  make it beside `LogServer`, and it keeps the order of the end, `end(endSessions)`: refuse the calls waiting for the
  store, end the sessions (`McpServer.stop`, or the one session of stdio), let the logs go. `mcp/log_session.LogSession`
  is one session over it: its tools, its `McpSession`; its `end` ends its calls, then closes the investigations whose
  last call was its own (`Investigations.closeLastCalledBy`: a call knows its client and legacy session,
  `CallContext.caller`, `Caller`; the investigation keeps that of its last call, `lastCaller`); not on the store's
  thread, since it takes the lock of the logs. The idle look of `McpServer` closes the investigations idle past
  `McpServerSettings.investigationIdle` too (`Investigations.closeIdle`, by `lastActivity`; one whose program runs is
  never idle); a name closed is remembered with why and when (`closedNames`: `mcp/closed_names.ClosedNames` under the lock of
  `Investigations`, the last `maxClosedNames`) for the
  answer to a call that names it; `set_investigation_result` alone is taken of a closed name too, closed by the user as
  well, and is noted as its last call (`Investigations.noteResultCall`). The user closes an investigation from the window (`McpServer.closeInvestigation`,
  on a thread of its own: its logs let go wait for the store's thread; `ClosedBy.user`): its programs stop
  (`InvestigationRun.stopped`, asked by the stop of run_script) and their calls answer `userClosedText`, a later call
  naming it (but `set_investigation_result`) is told the same words, `create_investigation` of the name makes it with a note to check the user wants
  it (`closedByUser`); there is no channel from the server into the model's conversation, so the server stops and
  tells. The window reads `Investigations` (`list` and `closing` with the programs running, `closedNames`): its lock is
  never held while a call waits for the window. Locks: `add_finding` adds to `Findings` under the lock of
  `InvestigationLogs` (`look`: its log can't be let go in between, so the closer finds the finding), never the other way: the
  lock of `Findings` is a leaf, and what `Findings.onChanged` runs takes a leaf at most; `IdHistory`'s lock is a leaf (`InvestigationLogs` writes it under its own,
  `UserTabs` under none); `Investigations` calls `InvestigationFields`, `InvestigationLogs.release` and `releaseOne`, and
  `onWork` (`InvestigationResults.markWentOn`, its lock a leaf), outside its own lock.
  `mcp/log_server` (`LogServer`: what the owner gives a server over the logs, `LogSession` serves over it; `newLogServer` makes the
  server of this machine: home folder, zone, the instructions for the model, `serverInstructions`). The texts the server gives the model
  (its instructions, the description of each tool, the texts of the API of programs in its folder api) are files of `engine/source/mcp/texts/` (`mcp/tool_texts`: `toolText`, built in;
  `filled` puts a value of the settings in place of a `{{name}}`): edit them as text, a rebuild takes them in;
  before a change of what they advise on searching a log, read `docs/research/log-analysis.md`. Without a window (`mcp/headless.serveHeadless`) the caller's thread is the store's:
  its loop waits for a work (`QueueStoreThread.pump(wait)`, woken by `run` and `wake`) and
  dispatches the events of the documents; one session over lines of JSON
  (`mcp/line_connection`: over a pair of `File`s, a write that fails ends it) until the end of
  the input or of the output.
  Nothing to its left knows of MCP: what the core needs of the documents is added to `domain`
  as a general ability. Sciter-free, tested.
