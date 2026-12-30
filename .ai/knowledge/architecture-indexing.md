# Indexing, Threads and Archives

Part of `.ai/knowledge/architecture.md` (the overview: data flow, packages, where to look).

## Indexing and Threads

- A document reads its descriptions (a FIBEX: `Document.loadDescriptions`, the opening of a
  choice with them too) on a `BackgroundSlot` of its own, `LogDocument._descriptionsSlot`:
  the slot of the index is busy with its passes. The end of a read, whatever it was, is a
  `DescriptionsLoaded` of the document's bus, published once the slot is idle; taken on the
  UI thread if it is of the last request (`_descriptionsRequest`), else dropped and the read
  asked after it started. A request gives the running read up (`withDescriptions`' `stop`),
  so closing a document doesn't wait for a long read.
- A work over a file sent in a log runs as an `AttachmentJob` (`ui/attachment_job`: a
  `BackgroundSlot` of its own, a field of its owner): it reads an `AttachmentBytes` opened on the UI
  thread (a hold of the log), so it needs neither the document nor its lock; it ends done, cancelled
  or failed (an Error too), the file closed. The session polls the ends in `takeScriptCalls` (a slot's
  `onFinished` runs on the worker, where the script can't be called). Its works: the save
  (`ui/attachment_save`), one at a time in the application (`ui/attachment_saves`), cancelled and
  joined only when the application ends; the read of the text (`ui/attachment_text_read`), one read
  wanted a document (`ui/attachment_text_reads`): a new read, the tab closing or its log opened anew
  (`AppSession.reopen`) cancels the one before and never tells it; a read given up is joined once it
  ended (never waited for on the UI thread), every read when the application ends. The worker makes
  the text in UTF-16 (`ui/dom_text`, `safeForDomUtf16`); it goes to the script apart from the JSON
  (`ScriptCall.text`, `onAttachmentText(docId, {read}, text)`): the UI thread neither converts nor
  escapes it, the script parses only `{read}` and takes the read it waits for.
- `LogIndex` runs one pass at a time in a `BackgroundSlot` (`runPass`; an `Error` in it is fatal,
  `architecture.md`, Fatal Errors). A pass brings the
  indexes up to date, each over the range it doesn't cover yet: the offset index over the new
  bytes of the source, the filter index over the new records, the search index over the new
  rows of the main view, then the time summary over the full blocks of records the round added (the last
  stage); the stages take turns until none has anything left, a part at a time (`followRecords`) while another
  follows or the time summary follows the load (`partOf`). A rebuild is the same pass from zero
  (`setViewFilter`, `setSearchFilter` clear and reset). A cancelled pass leaves what it did:
  a request that comes while one runs stops it and the next pass goes on, so a filter and a
  search asked for while the file loads run with the load. With the source lost no pass comes
  next: what the stopped pass ran fails (`LogDocument.endRunning`). While the first bytes of
  an empty file or a stream are told the pass is put off (`detectPending`): a filter or search
  asked meanwhile waits for it, or ends at once on a cancel, a loss or a `ReopenWanted`. Don't add an operation that builds
  an index whole, apart from a pass.
- The offset index of a source that is read into a buffer (`ReadableSource`: a file,
  `FileSource` over `MappedFile.readAt`) is built through a `ScanWindow` (`domain/index/scan_window`),
  not through the mapping: a file bigger than the memory left to it comes through `data()` a page
  fault at a time, about a tenth of the speed of its disk, and in blocks it keeps up with the disk
  (`docs/experiments/2026-12-16-dlt-read-window.md`). The window is a buffer the worker of the index
  owns (`LogIndex._window`): `findRecords(store, tail, final_)` reads the next block when
  fewer than `ahead` bytes are left past the scan, carries the unfinished record to the start of the
  buffer (nothing is read twice) and calls `RecordStore.findRecords(window, base, final_)`, which gives
  the offsets of the source. Three things it keeps to: the bytes of the window end at the tail of the
  source (`final_` goes to the format only when the window reaches it: a record cut by the end of the
  window waits as one cut by the end of a growing file does, so a format must decide by the bytes after
  a record as a source that grows gives them); it never starts at the place of the scan but `lead`
  bytes before it (a format takes a `from` near the start of its data, 0 or the size of a header of the
  file, for the start of the file: `LogFormat.scanRecords`); a record longer than the window makes it
  grow, up to `ScanWindow.defaultLimit` past the place of the scan: beyond it (a format that waits at
  a length it can't believe, a block of a capture of hundreds of megabytes) the window lets its buffer
  go and that bunch is split from the mapping, as it was before the window, so the memory never holds
  a file. `LogIndex` gives the window the source once (`RecordStore.readableSource`, null for a stream
  or an archive: `ScanWindow` then serves from `data()` as before) and lets its buffer go at the end of
  a pass. A format that decides by bytes that the window moves out (more than `lead` before the place
  of the scan, bytes of a file rewritten in place) would break it: a log only grows. The other
  stages read through the mapping. The scans that decode (the filter, the search, the count for the statistics, the folds of an agent's
  program: all by `eachDecoded` of `domain/index/block_loop`; the scans of trees by `log_algebra/node_block`, if the check of a tree reads every candidate) first read the bytes of their records in big pieces and drop them
  (`ReadAhead`, `domain/index/read_ahead`): the pages are in the cache of the system by the time the records are
  decoded. Only a source that reads for several threads at once
  is read so (`ReadableSource.readsInParallel`): a file on Windows isn't, its handle does the reads one by one, so the threads of the scan would wait for each other (and
  the poll of the UI thread for the folds of an agent's program; not for the passes, during which nothing polls). It is a hint, so what a scan finds doesn't depend on it; records far from one another in the log (a view that
  shows few) are not read ahead, and past the records asked for it reads only once they go on from those read before
  (a few left out between don't matter), in pieces that grow with what was read so, up to 512 KB (`ReadAhead.defaultPiece`). A stop of the scan is
  asked before each piece and gives the block up at once, so a piece is kept small: 1 MB is a tenth faster, but the close of a tab waits for the pieces begun. On a log that is in the cache already
  it costs about a tenth of the scan. The rows and the time summary read the pages alone, those
  the load just read being in the cache. A read that fails (its medium is gone) gives zeros and
  loses the file, as a fault of the mapping does (`enforceSourceAvailable` ends the pass).
- An anchor is taken while a pass runs too, as a request: `LogDocument.setAnchor` changes
  `_anchors` at once (the rows show the mark), queues the message (`_pendingAnchors`), stops
  the pass and gives the change to the index when it ends (`applyPendingAnchors`); the views
  built anew by a filter or a format asked for meanwhile take every anchor anyway.
  `LogIndex.updateAnchor` lists or unlists a message only where an index covers it (the
  `scanned` of its `MatchStage`): the pass lists the rest by its snapshot of the anchors. A
  row it adds or takes out of the filtered main view moves the positions the search covers
  with it. It tells the rows it changed (`RecordRows`): in the answer of `LogDocument.setAnchor` when no
  pass ran, by `AnchorApplied` when it was pending (both reach the tables by `ViewListener.anchorChanged`), so the
  tables edit their rows by what changed, not by counting rows that grow meanwhile. With
  anchors and no search the search stage still follows the load (`LogIndex.partOf`), not a
  filter alone, which would scan slower in parts: the search view
  lists them while the file loads (the machine's `ListingAnchors`).
  The anchors a file had last time (`importAnchors`, at open) are listed so too: a `quiet`
  search request (`PendingRequest`) builds the search stage anew with no operation told, so the
  view shows them as they come (`ContentGrown`) instead of a "Searching" it wasn't asked for.
- The last record of a format that can tell what of it may be read (`UnfinishedRecordFormat`) is shown while it may
  still grow, so what a filter and the search made of it may be otherwise once more text comes. The pass that read
  the text tells it at once (`LastRecordGrown`: the row is measured again while a search goes on) and remembers the record;
  `LogIndex.recheckGrown` checks it between passes, on the UI thread (`LogDocument.passFinished`, however the pass ended),
  and puts its row in or takes it out as an anchor's (`LogIndex.place`, shared with `updateAnchor`). A text is another one by
  its end or its last bytes (`Bunch.lastChanged`): a writer may write over an end mark of a file (`utils/rewrite_watch`), so
  the end may go back. Views to be built anew are not checked: the pass reads the text itself.
- A filter or a search asked while the sort by time runs waits for its end and is told so first
  (`OperationWaits`, once; the told mark is the request's, `PendingRequest.told`;
  `LogDocument.tellWaiting`): the machines show it waiting (`FilterWaits`, `SearchWaits`:
  `FilteringView`/`SearchingView.waiting`, the rows there were kept), its Cancel drops it at
  once (`cancelWaiting`: Finished(Cancelled); the main view goes back to what it was,
  `MainViewContext.waitsOver`, `SearchViewContext.waitsOver`), no pass coming ends it failed
  (`endRunning`). A format asked meanwhile waits for the sort untold. A filter dropped so is
  dropped alone: a search asked with it still runs after the sort, over the view as it was. A
  search dropped leaves the one before it, its results and its query (`cancelSearchView` answers
  the chips of the search kept with their colors, the bar shows them: `keptSearch`,
  `SearchBar.restoreKept`).
- `Document.requestCancel` tells what it did (`CancelOutcome`: none, stopped, dropped): the
  session puts the filter sets back whole to the view's (`DocumentFilters.restoreShown`: boxes,
  rules edited, sets added or removed: the panel says what the table shows) and filters anew
  only a view a stopped filter left incomplete (`restoreShownAndFilter`). Sets changed back to the
  filter the complete view shows while another waits (`DocumentFilters.asShown`: boxes and
  rules as `markShown` copied them, names aside) are told so (its `dropWaiting` delegate:
  `dropWaitingFilter`, not over a view left incomplete) instead of filtering; `DocumentUi.builtNow`
  takes no waiting view for one built.
- The operations the views see (`OperationStarted / Progress / Finished` of the load, the
  filter, the search) overlap. They are the document's: `LogIndex` reports only its own
  facts, `PassProgress` (its positions: bytes split, records the filter covers, rows the
  search covers; throttled, and every time the load reaches the end of its bytes or the
  filter covers the records after it), `IndexGrown` (rows its positions don't tell of) and
  `PassFinished`. `LogDocument`, which knows which operations run, makes them their
  progress and their ends on the UI thread (`domain/operation_progress`: a stage is as far
  as the one it follows) and decides when a view no operation fills is told
  `ContentGrown`; nothing about the operations is kept in the index. `OperationProgress`
  carries all of them in one event (events of one type override each other in the queue). `Document.dispatchEvents()` delivers
  the events on the UI thread. The load and the filter tell their end apart, as soon as they
  have nothing left: the file may be loaded while its filter still fills the main view (the
  main view machine goes on as `Filtering`, the same content). A failure is of a stage
  (`PassFinished.failed`): a filter or a search that fails leaves the file loading; a cancel
  names its operation (`Document.requestCancel(Operation)`).
- A source may grow (its bytes don't move): every open file does, `FileSource` follows it
  (`docs/stories/growing-file.md`). It is a `PolledSource`: `LogDocument.dispatchEvents()`
  polls it every `pollInterval` while no pass runs, through `LogIndex.poll` (the store owns
  the source; the index asserts no pass runs), then starts a pass when the index is
  `behind`; the views stay ready and `ContentGrown` tells them to count their rows.
  What a source tells of itself is one value, `ByteSource.state()` (`ByteSource.State`:
  `tail` where its bytes end, `received` how many came to it, taken or not, `flow` idle / expectsMore / ended, `link` online / retrying /
  disconnected, `unreadable` the bytes can't be read any more, `spoolFailed` a stream ended
  because its spool can't be written, `State.spoolLost`); a pass takes it once and the
  bytes up to its `tail`. A connection gone is not an unreadable source: what a stream gave
  stays readable, only `unreadable` (a file whose disk is gone) stops the index. Whether a log
  is a stream is told by its source alone, once for its life (`ByteSource.isStream`): by it the
  document shares the capture and tells the waits of a stream, a loss is worded as a stream's,
  and a log that numbers no more records ends full instead of failing; `RingSource` says only
  that the source can be trimmed and stopped, and `SharedSource` only that the capture can be
  held twice. The UI asks the path instead (`isStreamAddress`: whether it is an address, known
  with no document open, as in the recent list). A file is
  never expected to grow and never ended: it is found grown when it is
  polled, and a record cut by its end waits for its rest where it is (the scan stops at its
  start, `LogIndex._tailWaitedAt`), a text line without its line break included. The last record of a
  text format is shown meanwhile: a cut line once its columns are final, a record of several lines (dmesg kmsg, custom text) by the whole ones
  (`UnfinishedRecordFormat`). A source that ended (a stream whose connection is
  gone for good, a source whole in memory) lets the record out (`final_`: a text line is
  taken as it is, an incomplete DLT record dropped, the open messages of a `PartedFormat`
  closed), and `LogIndex.behind` starts a pass for it without new bytes. What was taken
  stays: `Records.decode` gives the format the data up to the next record (the last one: up
  to the bytes split when the `Records` was given, or read of it while it is unfinished), so a text record doesn't take the bytes
  written after it. The document is complete (`DocumentState.complete`, computed:
  `!expectsMore && indexed`, no event yet: the interface will tell it when it shows it) when
  nothing is on its way and every record of the bytes taken is found; `loaded` is once for good,
  complete is not. A DLT record whose length runs past the end of the data waits for its rest,
  a corrupt length too unless the bytes prove it broken (`.ai/knowledge/formats.md`, `endBeforeWholeRecord`): one
  not proved hides the records after it until the file grows past that length. A stream (`log_core/stream_source`: `StreamSource`) is a
  `Transport` (`log_core/transport`: blocking `read`, `link`, `stop`; it reconnects by itself,
  and `stop` must break every wait of it) read by a thread of the source into a spool file,
  which the reader maps as a growing file (`PolledSource`). The writing side is `SpoolWriter`
  (the thread, the file, the atomics `_written`, `_life` (`done()`: the thread is finished, whatever ended it) and `_failed` (the spool can't be written); a thread that ends by itself, on a spool it can't write too, stops its transport and reads it to the 0 where it lets its port go);
  `state()` tells the bytes counted (`tail` = the least of the mapping and `written`: a write
  that failed halfway leaves bytes past it), is `ended` only once the last bytes are polled in.
  A mapping that can never follow the spool (`MappedFile.room`, `StreamSource.spoolRoom`: used
  up or never there; a failed map that may pass is tried again by the next poll) stops the
  stream taking bytes (`RingSource.stopTaking`): it ends with what is mapped, readable. A stream
  is to keep about `spoolLimit` bytes (`RingSource`, `docs/stories/stream-ring.md`): its document
  trims the head of the log between passes (`domain/ring_trim`: the policy, `LogIndex.trim`),
  and `RecordStore.trim` releases the bytes of the records gone. It cuts up to the bytes split
  into records (`trimBound`; not past the last record while a message is open, nor past the lowest
  offset held: `RecordHold`, RAII, its offset kept by the store while it lives, a lease holding from
  its first record, a file opened to be read from its start; while a file of a stream is saved,
  the spool may grow past `spoolLimit`, a decision: the file is not lost). Leases give way: once the
  bytes outgrew the limit by much and only leases keep the head (`ring_trim.roomWanted`),
  `RecordStore.askRoom` sets an offset; a lease from before it is asked
  (`Records.yields`, seen by `givesUp`), one taken later begins past it. It doesn't grow while a
  lease asked is held, and is taken back by `lease()` with none left if another hold keeps the room. The last record
  stays unless more bytes without a record follow it than a record can be (`lastRecordRoom`),
  an open message closes after that many too (`RecordStore.append`),
  and a log that makes no record (a format that doesn't read the stream) lets its bytes go too,
  or its spool would have no limit. So a trim may take bytes and no record (`StoreTrim.moved`),
  and the live bytes may begin inside what a format would call a record; every reader of the bytes
  stops at the head (`State.head`: the format detection reads `data[head .. tail]`, the index and
  the catalog of transfers only what they hold; a reader that holds the log reads from its hold on:
  below the head nothing can be read, on Windows a read there faults). The holders of a
  `SharedSource` (documents read over one capture: one opened anew in the place of the other, or
  read beside it) each tell where they let the head go, the source releases as far as all of them
  did (a hold of another store could read below: a store reads down to its own head, not the
  source's), at a release or a poll on the thread that polls, not when one closes (a store
  closes on any thread), and takes no more once all of them asked; the policy decides by
  the first live record, which a trim moves either way. A document that will trim no more (it
  failed, its source is lost) tells its stream to take no more bytes (`RingSource.stopTaking`),
  and so does a holder that follows a document no more: `AppSession` tells one whose reopen
  failed (`Document.giveUp`), or its spool would grow with no limit; such a document says its
  source lost itself, so that its views and the mark of its tab agree and Retry opens it anew. Such a
  holder that lives on would keep the head while another holder takes on, and it can't be left out
  of the minimum (it reads down to its own head), so it follows the others: between passes its
  document trims to the least head they let go (`SharedSource.followPoint`, 0 for a holder that
  didn't ask to stop or with nobody to follow) instead of by its own policy, past what it split
  too (`RecordStore.trim` with `pastScanned`: every record before the cut goes, the last one and
  an open message too; the holds and leases still bound it, the leases asked for their room as
  usual). A full store's document follows the same way, though it hasn't failed. The head is
  released at the start of a record (or among bytes of none),
  `State.head` tells it at once, the thread of the writer punches the hole between its writes
  and as it ends (`AnonFile.release` through `SpoolHoles`; a file system without holes keeps
  every byte), on Windows the private memory of the head goes too (`MappedFile.dropHead`: a
  read below the head there is a fault nobody catches). The spool is an
  `AnonFile` (`utils/anon_file`): a file made in `sourceTempFolder()` of `log_core/temp_folder` whose name is
  removed at once on Posix (`mkstemp`, `unlink`), deleted on the close of the last handle on
  Windows (`FILE_FLAG_DELETE_ON_CLOSE`), so that nothing is left on the disk after a crash or a
  kill and nothing is cleaned at the start; the writer writes at offsets (`pwrite`, `WriteFile`
  with an offset) and the reader maps a copy of the handle (`MappedFile.of`). A closed source
  keeps its last tail. A transport keeps its `TransportState` (stop asked, link told) and
  `RetryPace` (one attempt per delay at most) from `log_core/transport`, and a `WakeSignal`
  (`utils/wake_signal`: a pair of sockets, fired once for good) that its `stop()` fires: every
  wait of the thread that reads waits on it too (`waitForAttempt`, `select`, `poll`), so a stop
  breaks it at once, with no slices to wait out.
  `close()` stops and joins the thread: the holder calls it once no pass reads `data()` (the
  slices are gone), never from a finalizer, and always (a source not closed leaves a thread, and
  its spool until the process ends). It waits `SpoolWriter.stopWait` at most (the UI thread
  calls it): a thread that doesn't end by then (a resolver, the open of a device) is left, a
  daemon, and it closes the spool itself as it ends: who closes it is decided once
  (`SpoolWriter.Life`, changed by a `cas` only), so the descriptor is never closed under a write.
  `TcpTransport` (`log_core/tcp_transport`, `std.socket`) is the first transport: a client that
  connects again at every loss (`retrying`, at most one attempt per retry delay) and never ends
  by itself; `stop()` shuts the connection down and fires the signal that the wait of a connection
  under way, the pause and the read wait on (not the resolver of a host name): a read never waits in
  `receive`, which on Windows doesn't return when its socket is shut down.
  `UartTransport` (`log_core/uart_transport`, over `utils/serial_port`: a tty of Posix, a COM
  port of Windows, 8N1 raw) opens the port again when it is gone or not there yet, with the same
  rate of attempts; a read of the port waits on the port and the signal (`SerialPort.read` with a
  wake handle, `poll`), on Windows in slices of 50 ms (a `ReadFile` the signal can't break), and
  the port is closed by the thread that reads it.
  `UdpTransport` (`log_core/udp_transport`, `std.socket`, IPv4) listens on a local port of every
  address (`UdpEndpoint`; the tests bind the loopback): `online` once the port is bound (whether
  anyone sends can't be told), `retrying` while it can't be (another program holds it), with the
  same rate of attempts; a non-blocking socket waited on with the signal by the thread that
  reads (all three pause by `waitForAttempt` of `log_core/transport`). A datagram is made bytes by `DatagramFramer`
  (`log_core/datagram_framer`, socket-free): an empty one is skipped (a read of 0 ends a
  stream), the stream is text or binary by its first datagram with more than NULs
  (`looksLikeText`, decided once), a text one loses its trailing NULs and gets a "\n" when it
  has none (else its last line waits and the next datagram glues to it); a read takes every
  datagram already there that fits. The boundaries of binary datagrams are lost in the spool.
  Multicast is not there yet: where it goes is in `docs/backlog.md`.
  A stream is a document by its address, written as a "path" (`log_core/stream_address`:
  `tcp://host:port`, `serial://<port>?baud=N`, `udp://:port`; a bad one is refused with a reason), so tabs,
  recent files, the format chosen for it and `findBySourcePath` take it as they take a file;
  what differs between a file and an address is in `sourceKey` (the spelling used as a key: the
  recent list, the open documents), `sourceExists` and `sourceDisplayName` (the name of a tab),
  and the same address opened twice shows its tab, not a second capture.
  `log_core/source_open.openByteSource(path)` is the one place that makes a source of a "path"
  (`LogDocument` opens through it): a file, a file of an archive (below), or a stream with its transport and an anonymous spool
  (`sourceTempFolder()` of `log_core/temp_folder`: a disk, `/var/tmp` on Linux unless TMPDIR is set, the temp folder of the user
  elsewhere; the temp folder of some Linux systems is memory). The format
  of a stream is detected by its first bytes, as of a file empty when opened. Opened anew in another format (the first
  bytes tell it, "Reopen as") a stream keeps its capture, which can't be had again:
  `Document.reopenedOver` gives a document over the same source (`log_core/shared_source`:
  closed by the last holder); Retry (the source lost) has the source anew, a new capture. A format
  guessed before the first bytes, or by few lines (`KnownFormat.guess`), is not remembered for the log; a
  format chosen (by hand, or remembered) for a source with no byte yet is, but its variant is a
  guess till the first bytes tell it, each time the source is opened empty (`domain/first_bytes`). The
  mark "auto-detected" of a stream's list of formats comes from the bytes taken
  (`Document.detectedStreamFormat`, kept by `domain/detected_stream_format`), of a file from its path (`ui/detected_formats`); a stream
  of the recent list has none. The anchors (numbers of records) of an address are not kept
  (`isStreamAddress`). What the tab of a stream shows is a kind-free `StreamStatus` the document
  tells (`domain/stream_report`: what is told and when, the wait of a stream without a record
  too; `domain.document.streamStatusOf`: link, ended, failed = `spoolFailed`, `sourceLost` or
  the document done for (`DocumentState.error`),
  receiving = the bytes that came to it (`ByteSource.State.received`, told with no poll, so while a pass runs too) grew within `StreamReport.receivingHold` by the document's clock: time
  for what is shown, not a guess about records), told when it changes and the first time
  (`StreamStatusChanged`, forwarded by `DocumentStore`); the ui decides which documents are
  streams (`ui.md`). A stream had from a port of this machine instead of a connection
  (udp, serial: `StreamAddress.byPort`, `byPort(path)`) is told to its main view machine by `DocumentUi`
  (`makeMainViewFsm`, `MainViewContext.byPort`), which only carries it into
  `StreamConnectingView` / `StreamWaitingView`: `resources/status-view.js` words them (the
  title "Opening the port..." instead of "Connecting...", the details of both by the port); `domain`, `StreamWait` and `Transport` don't
  know the kind. A new kind of stream is:
  `StreamAddress.Kind` with its scheme in `parseStreamAddress`, `isStreamAddress`, `toString`,
  `sourceDisplayName` (its kind as the dialog names it, then where it comes from) and maybe
  `byPort` (`log_core/stream_address`), the `final switch` of
  `openByteSource` (`log_core/source_open`) and of `streamFields` (`ui/recent_files`), and the
  window: `resources/stream-form.js` and `resources/stream-dialog.htm` (a button of `#kinds`, a
  group of fields shown by the attribute `kind` of `main`).
  A file truncated, or written anew in place and no shorter (`PolledSource.truncated`; the last bytes of
  the file compared once it was written since, `utils/rewrite_watch`), or empty
  when opened and of another format (or, a format chosen, another variant) than it was opened
  with by its first bytes (`LogDocument.detectAnew` over `domain/first_bytes.FirstBytes`: told
  once enough came or after `detectWait`, again while no format reads them and they come, given up
  when the head is full, nothing more came for `detectWait`, or `detectLimit` (5 s) passed; passes wait for them unless a
  format was chosen; a format chosen the bytes don't show, another one does, stays as chosen, its
  variant too; one whose columns the lines tell, custom text, waits for them however long and is offered as `BetterFormatFound`), is opened anew: the document publishes
  `ReopenWanted` (with the format the bytes tell) and builds nothing more, going on as it is, so
  that `AppSession` sees the format change; it opens it in its tab (`reopen`; a stream keeps its
  capture, above; the script's `onDocumentReopened`). First bytes that confirm the format of a log
  chosen publish `FormatReplaced`; of a format whose creation reads the head
  (`FormatInfo.readsHead`: pcap, its interfaces; Vector ASC, the base of its numbers and its start) they publish `ReopenWanted` with the same choice
  instead, so the format is made by the head and its descriptions are read the usual way (a format
  swapped under a FIBEX still being read would lose the head when the FIBEX comes).
  A format detected by few lines (plain or custom text: `registry.linesToTell`) stays a guess (`KnownFormat.guess`), and
  `LogDocument` detects it again as lines come (`domain/format_recheck.FormatRecheck`, which waits for lines while the records are
  shown; `FirstBytes` waits by time before there are any): by enough of them for good, before that once a log shown as plain text went
  quiet. The same answer by enough lines publishes `FormatReplaced` (to be remembered), another one `BetterFormatFound`,
  which the holder may leave: the document goes on as it is, unlike after `ReopenWanted`. `AppSession.takeBetterFormat` opens
  the log anew in its tab, unless an anchor or another holder (`DocumentStore.holders`) has numbers of its records, it is
  sorted by time or being sorted (the order would be lost), the source is lost, it can't be opened or the path has another file by now (`Document.isSameLog`): nothing changes then.
  No pass starts while the holder answers it. A guess left so (`KnownFormat.outdone`) is no longer joined by an open that
  detects the format, of the window or of an agent (`FormatRequest.readBy`), and no guess is joined for a format remembered (the same rule).
  Custom text chosen stays chosen, but columns told by few lines are a guess too (`KnownFormat.columnsGuess`): detected again
  likewise (the template only), the format remembered without the template till then.
  A guess makes the file forget the format it had, but is remembered with the anchors of a file, whose numbers are of its
  records: from the first to the last of them (`AppSession.choiceToKeep`, `rememberFormat`: only a tab changes it).
  How the format was told is one value with the choice (`domain/known_format.KnownFormat`, `Document.knownFormat`), which
  answers what follows for the next open: what is sure of it (`sure`: remembered, and what Retry and a truncated file are
  read by, so a guess is detected again, and kept only if no format is detected: `AppSession.reopen`), what to read by once
  lines told better (`choiceAnew`), the origin of that choice (`originAnew`), whether the format and its columns stay as they are at the next open
  (`forGood`: what is kept by the kind of the logs, a query pinned, waits for it). A format chosen for a log with no byte is not
  for good till its first bytes confirm it (`FormatTold.chosenByNothing`); custom text whose lines have no columns never is.
  The descriptions (a FIBEX) are the user's, no part of a guess: they stay when the format is detected again or the same one
  is picked, not in another one picked; `FormatRequest.pick(id, had)` carries them, so a document decoded without them isn't joined
  (one whose format takes none, `FormatInfo.takesDescriptions`, is).
  `AppSession.reopenAs` (Reopen as of a tab): a format of the same records (`FormatChange.decoding`)
  is read anew into the same document (`reopen` over `DocumentStore.replace`, as Retry); other
  records are another document, in the place of the tab (`DocumentTabs.replace`: its place and
  whether it is active): one another holder holds already if it reads them (`heldToJoin` with
  `FormatRequest.pick`, `joinTab`'s `filterJoined`: the filters of the tab, no anchors of the file
  added), else one opened now (`openAnew`: over the capture of a stream or of a file still
  unpacked, `reopenedOver`, which works beside a document still held). The tab before is let go
  by the code of closing it (`letTabGo`: its UI side, its hold, the window told the id closed; on a
  document that lives on, what it filtered and searched goes, `Document.filterAnew(null, null)`, and its order by time (`showFileOrder`),
  amid a load and on a stream too, where `requestCancel` leaves a filter running with the load); a save of a file sent in the
  log goes on for the new id (`AttachmentSaves.moved`). It answers the id the tab shows then
  (`ReopenResult`); the script moves the panel to it (`ui.md`, Document Panels).
  The user may pick a format (`AppSession.reopenAs`, `openFileAs(path, formatId)`, an empty id
  detects the format again, `openFile(path)` opens as it was last time: the factory
  gets `ChoiceOrigin.picked` (`remembered` for the format of the last time, `given` for a finding's and a reopen's, `detected` when the document a reopen replaces was detected, its first bytes telling the format or not; the variant they tell of a chosen one stays chosen; `KnownFormat.detected`), `LogDocument` takes the variant and encoding of `registry.choiceFor` and no
  other format stands in for one that can't read the file; a `FormatException` says why:
  `unrecognized` (detection) or `unreadable` (the format asked for), the failure of the system
  is any other exception; `OpenResult.failureJson` carries the `kind`). Opened anew but by
  Retry (a format picked, a file truncated or told another format) the file loses its anchors,
  in the document and in the recent list: a record number may name another message now. Retry
  keeps them while the records stay the same (`formatChangeOf`); the filters stay always. One
  predicate of `reopen` decides it (`AnchorsOnReopen`, given by the caller); the handler of
  `ReopenWanted` drops the saved ones at once, so a reopen that fails and a Retry after it
  don't bring them back.
  A document is never given a format of other records in place: its holders keep the
  columns of the format they opened it with (`DocumentFilters`). But an id outlives its
  document when the file is read anew as it is (Retry, `ReopenWanted`: a file truncated, or told
  its format by its first bytes): `DocumentStore.replace` may put a document with other columns under it, and
  whoever keeps state by that id (the rows and the column set of its tables) is told by
  `AppSession.reopen` (`ViewListeners.columnsChanged(docId)`, for the records changed only):
  a holder added later is told by it too, or paints the new rows by the old columns (a crash
  once). If it can't be opened, it
  is shown lost, with Retry. Room to grow: `utils/mapped_file` reserves address space after the file
  (`roomFor`, or the room asked for: `MappedFile.of`, a stream's `spoolRoom`, the usual one
  when that much can't be had) and maps the new pages there (`MappedFile.grow`), the slot of
  the fault handler growing with it. On Posix a grow maps a step (`growStep`) past the end of
  the file at once, every growing file alike: macOS keeps each mapping a region of its own, a
  piece a poll would make millions in days; data() never reaches the pages past the end (they
  fault), and a file system that refuses to map past it gets what the file has. On Windows (placeholders, Windows 10 1803+) whole 64K pieces of
  the file at its open are a view, the rest and what is written later are read into private
  memory after it (`readTo`, at most `readPerGrow` a grow), and the fault handler guards the
  view only. Without room (an address space limit, an older Windows) a file is mapped as it
  is and doesn't grow.
- The filter and search indexes are built in parallel blocks on `std.parallelism`'s task pool
  (`utils/parallel_scan`), appended in order as the blocks before them are done; the offset
  index is built sequentially. A format and a filter are called from several threads. A block
  checks a cancel, a lost file, records closing, a lease asked for its room (`Records.yields`) and the stop of the scan (`ScanStop`: a
  failed delivery) every `stopCheckRecords` records, and all but the stop again before it is
  delivered (`Records.givesUp`): a block cut short is never delivered,
  the scan returns false. The index grows block by
  block while the scan runs: keep it so, the results are shown before the scan ends.
- `LogIndex` is the holder of its parts (`domain/index/`), which are not thread-safe: it owns
  the mutex, the worker and their lifetime. The parts:
  - `RecordStore` (`record_store`): the source, the format (with what else it is, asked once:
    `FormatFacets`) and the offset index, which grows at its end; the ring of a stream lets its
    head go (`trim`), the numbers of the records left stay. The format may be replaced by one of the same records (`replaceFormat`, while no
    pass runs); a `Records` decodes by the format it was given with, so a reader of a lease
    goes on with the format of before. A format that is a `PartedFormat` (`log_core/log_format`: its records may be
    numbered parts of one message, pieces of a text cut at a limit, or byte ranges of one) has its parts joined into one record as they are found
    (`message_parts`, each record placed by `part_joiner`): `findRecords` asks the format, without the lock, what each record may
    be (`MarkedFormat.marksOf`, once a record for every question: a `RecordMark` byte a
    record of its `Bunch`), `append` asks `partOf` of those marked a part only, and of
    every record while a message of pieces is open (`PartJoiner.followsPieces`: what goes
    on with a cut piece has no mark), and of every 32nd while one of ranges is (its time
    gives a message up). Every
    record goes to the offset index at once
    but the later parts of a message: they are fragments of its head (the joined bit of
    its `OffsetIndexItem`), a list in the tables of `MessageParts` (`message_parts`: the
    joins and the fragments, placed by `PartJoiner`; byte ranges of a message, many of them open
    at once, by its `RangeJoiner`), which `Records.decode` follows
    (`Records.partsOf`: how many parts a record is joined of). A `Records` reads the joins
    of the messages closed when it was given (`JoinsSeen`).
    `length()` and `records()` stop before the head of the oldest message still open
    (`RecordStore.holding`): its text may still grow, and its join and fragments still
    change. The end of the data closes every message (a source
    may tell its end without more bytes: `LogIndex.behind` counts what is held then). A
    file never tells it: the document gives the messages of ranges up once one has held the
    rows for a second (`domain/held_wait`; `LogIndex.rangesHeldFrom`, `closeRanges`, which a
    pass does). An
    `append` that fails halfway leaves the store refusing every later one. A format that
    is a `TransferringFormat` (files its writers send in the log, the file transfer of
    DLT) has them cataloged as their records are appended (`transfers`): `append`
    asks `transferOf` of the records marked a transfer and gives the catalog the message
    with the number and offset of the record. A format with a Time column (a `TimedFormat`)
    may have the times of its records summarized by blocks (`time_summary.TimeSummary`, of the
    first Time column, `TimeSummaryOptions`), kept by the store (its life is the store's, its
    readers' the leases') and built by its holder as it loads the records (below: the time summary stage),
    of a file only. The load itself reads no time, but of a log whose times have no date or no year (`TimeKind.LocalNoDate`, `LocalNoYear`): the store counts the
    days or years of its records as they are appended (`counted_periods.CountedPeriods` by the rules of `clock_days.ClockDays` and
    `calendar_years.CalendarYears`, over a `period_list.PeriodList`; one writer, in order), by the times the scan itself gives
    (`ScanTimedFormat.scanTimes`) or those read where the bytes of the date change (`DatedFormat.dateKeysOf`: syslog, logcat; `times_to_count.CountedTimes` chooses, off the lock),
    and `Records` adds the day or year to every time
    it reads, `timeOf` and `decode` alike (24:01 after midnight, written 00:01). The day after the last step back may be
    another in `Records` taken later, so no block of the summary goes past it (`CountedPeriods.decided`). Switched off in one place:
    `FormatFacets.counted` not set. A date with no year is written out by `log_message.asWritten` (a year added is 366 days). The store gives the blocks to build (`timesBehind`,
    `timesCovered`) and takes them built (`appendTimeBlock`, under the holder's lock). A summary
    that can't grow is of no use from then on. A reader reads the blocks built below the length
    of its `Records`, counted with them under the lock (`Records.timeBlocks`, a `TimeBlocks`:
    none, or none yet), and the time of a record by `Records.timeOf` (`TimedFormat`, the
    column's kind only: one place), and what a record is to a file sent in the log by
    `Records.transferOf` beside `timeOf` and `partsOf` (none at once while no record of the log was marked a transfer,
    `RecordStore`'s marks of all its records taken with the `Records`, not the catalog: a lone end is marked though never
    cataloged; then `marksOf`, then `TransferringFormat.transferOf`; none for a joined record), asked by `LogIndex` with each row it fetches (`fetched`, after the decode, outside the lock:
    only the table fetches items, so only the rows on the screen and those copied pay; nothing of it goes through
    the decode or `LogMessage`) into `DocumentItem.transfer` (`RecordTransfer` of `domain/attachments`: its numbers;
    the name copied, `DocumentItem.transferName`), with the count of packets the start of the transfer of a packet told,
    read of the catalog for a packet only, under the lock taken once more (`LogIndex.packetsOfPacketAt`,
    `Transfers.packetsOfTransferAt`, a binary search of the packets in turn by offset: a packet keeps the index of its
    transfer, 16 bytes still; between the two locks the catalog only grows: the UI thread fetches and trims). What a `Records` reads of the format (`FormatFacets`: the
    format, parted, transferring, marked, timed, counted) is taken with it. The catalog keeps numbers only (the record
    that opened each transfer, the offsets of its packets in turn); `LogIndex.attachments`
    reads the opening record and the first packet of each (on the UI thread, without a hold: the
    trim is on that thread too) and `attachmentOf` makes the file of them, its name and its type, and `openAttachment` opens one to be read on any
    thread (`domain/attachments`: what a transfer is to the user; `AttachmentBytes`): the offsets
    of its packets in turn taken under the lock, the log held from the record that opened it
    (`RecordHold`), read after its document is closed or replaced too, closed explicitly once read.
    A pass publishes `AttachmentsChanged` when the catalog or its loaded state changed; the session
    writes a file of the bytes in the background (`AppSession.startSaveAttachment`,
    `ui/attachment_saves`: one save at a time, what the script is told; `ui/attachment_save`: an
    `AttachmentJob`, by `utils/whole_file`: beside the file, then in its place; a link stays and its file is written, a
    read-only one is refused, `WriteRefused` tells why by the path asked for), cancelled and joined only when
    the application ends; it reads the text of a file in the background too (`AppSession.startAttachmentText`,
    `ui/attachment_text_reads`: one read a document, a new one, the tab closing or the log opened anew
    gives the one before up; `ui/attachment_text_read`: an `AttachmentJob` reads and decodes it into
    UTF-16 for the script). Its promises across threads: the records below the length of a `Records`
    a reader was given are read by any number of threads while one writer appends after them, and
    while a trim cuts no further than the bytes held. The holder gives a
    reader its `Records` (under the mutex, or by starting the thread or task that reads)
    and lets the store go (`release()`) only once no scan reads it: `LogIndex` joins its
    worker first, and a scan returns only when its blocks are done. Closing the store (the
    last `release()`) frees the offset index too: it is a class, and the GC doesn't see that
    memory. A reader on a
    thread of its own (another holder of the document) leases the records instead
    (`Document.leaseRecords`, `RecordsLease`, taken under the mutex: a `RecordHold` from their
    first record, which may be past the store's (`askRoom`), so the ring cuts before them and not after; a lease of no records holds no
    bytes): the store is counted, `LogIndex` and each hold, and the last to let it go closes it, on
    any thread (a stream's source waits for its writer there). Records are read only under a hold at
    or before their first record. A hold kept by an object the GC finalizes never lets go (its
    destructor can't touch the store then): the ring cuts no further for good. Closing the document only
    marks the store closing (`Records.closing`) and doesn't wait for the leases: a reader of
    one may be waiting for the thread that closes it. A scan checks the mark with a cancel
    and a lost file, and whether the ring of a stream needs the room of the lease
    (`Records.yields`: it stops halfway);
  - `ViewIndexes` (`views`): the filter and search indexes, the rows of the two views, and the order they show the
    records in (`RecordOrder` of `record_order`: the order of the file, or by time). Three numbers: a position is a
    row of a view, a record its number in the file, a rank its place in the order shown; both indexes hold ranks
    (in the order of the file a rank is the record). `ViewIndexes` takes and gives records and positions: ranks
    stay in it, in `RecordOrder` and in the pass (the filter scans ranks, `MatchStage` counts them; `scanMatches`
    with `Found.offsets` delivers places in the range, the search's turned into ranks by `mainRanksOf`). Records added
    while sorted (`recordsInOrder`: the length of the views, of what the filter covers; those past it are unshown)
    join the order in the first stage of each round of the pass of the views (`LogIndex.growOrder`): those that go on
    in time at once (`order_growth.inOrderEnd`), up to the first whose day isn't told yet (`Records.timesDecided`: times with no
    date), the rest wait for a batch (`domain/batch_wait`: 65 536 records or
    a second, and 20 times as long as the last merge took, `LogIndex.lastMergeTime`: trial values; asked by the
    document while neither the filter nor the search of the user runs nor a table holds a press,
    `Document.holdMerges` by `AppSession.tableHolds`; after a hold the wait counts anew, `BatchWait.restart`, `LogIndex.markBatchDue`), merged off the lock
    (`mergeIntoTail`: the old tail from `firstMovedRank` and the batch, the filter and the search of the batch
    scanned by `LogIndex.batchMatches`). A batch shows records of a day not told yet as known then; if their day turns out
    another (`time_sort.SortedTimes`, kept by `ViewIndexes` with the order and changed with it only), the next batch takes them out of the order and
    merges them anew (`kept` of `mergeIntoTail`), and nothing joins the order before it. Whatever costs is worked out off the lock, and only put in under it: the
    order's tail (`domain/index/order_tail`: `planTail`, then `applyTail`, which copies it in or takes a block made for it, a
    quarter larger, a trial value: 12 bytes a span, and a quarter more of room once it grew; left of one span, the identity, its block freed with
    the plan off the lock) and
    the indexes' buckets from that of the first rank on (`SortedNumbers.replaceFrom`), by `ViewIndexes.appendOrderTail`
    and `replaceOrderTail`. `IndexGrown.tailMerged` → `OrderReplaced(tailMerged)` with the first row replaced of each
    view, whose tables reorder keeping their scroll, and what is picked if it is all above that row
    (`ModelChange.Kind.tailReplaced`, `RowChanges.tailReplaced`);
  - `MatchStage` (`match_stage`): how far the filter or the search of a pass has got;
  - `scanMatches` (`match_scan`): the parallel scan of a range for the anchored and
    matching records, over `Records` only: what another reader of the records (a search
    of its own, apart from the views) scans with too. It takes the pool its blocks run
    on (the shared one by default): a reader that shouldn't slow the window down scans on a
    pool of its own, and folds likewise. An optional `ScanProgress` counts the positions of
    the blocks scanned to their end in any order, ahead of what is delivered in order (a block
    waits for the ones before it): `log_algebra` hands it to every scan of an evaluation; nothing
    reports it to an MCP client, `run_script` has no progress. The loops of a block
    are in `block_loop`, with the check of a stop every `stopCheckRecords` and the progress, the body of a block a template
    argument: `eachDecoded` (`scanMatches`, `foldRecords`), which reads the bytes ahead and may stop there too, and
    `eachPosition` (`foldTimes`), which decodes nothing. The scans of trees take its
    constants only and have a loop of their own: the stop and the reading ahead in `log_algebra/node_block` (its module comment: what is asked and where), the batches,
    each begun by asking for the stop, and the progress in `log_algebra/node_scan.blockNumbers`; a change of the stop or the progress goes to all three. A scan in portions drains the blocks in flight at the end of a portion and starts none
    (`utils/parallel_scan.portioned`): no block is scanned twice, a portion runs over its time by the
    blocks in flight;
  - `foldRecords` (`record_fold`): the parallel fold of a range over `Records`, for another
    reader (a count by a value, the first and the last record of a group): each block folds
    into an accumulator of its own, merged in the order of the blocks (`parallelFold` of
    `utils/parallel_scan`), so nothing is decoded again on one thread; `foldRecordsAt` tells the
    fold the position of each record too, and a block may write the caller's memory of its own
    positions, which the merges of it and the blocks after it see (the contract of `parallelFold`:
    no block writes once it returns). A reader apart from
    the window scans and folds on a pool of its own: on the shared one its blocks queue
    before those of an index, and closing a document waits for its index's scan;
  - `ProgressReporter` (`progress`): publishes the `PassProgress` of a pass, throttled;
  - the time summary stage (`LogIndex.buildTimes`, over `foldTimeBlocks` of `time_scan`, on
    its `foldTimes`, the times of records by positions folded without decoding: a
    block of the summary folded from the times of its records, `Records.timeOf`, in parallel
    (a time unset, `log_message.timeSet`: a moment of 0, as a DLT record without a storage time, is no
    time there, in `TimeColumn.timeOf` and in the values of a record, `column_values.writeColumnValues`:
    "-" in a cell, no value in the answers of MCP and the keys of the engine),
    delivered in order, a block of a lost file never). The store keeps a summary of a file of a timed format
    (`RecordStore.timesUsable`; never of a stream, its records come and go), and the passes build it as they load: the stage is the last of each
    round of a pass of the views, after the ends of the load and the filter were told, and builds every full block the
    round added; the load goes in parts while it follows (`LogIndex.timesFollowLoad`, `partOf`), so the summary reads
    the records of a part while their pages are still in the cache, not the file once more after the load. It sets no
    `worked`: it builds all it has to. A pass with only the time summary behind (after a cancel) runs that stage alone, no
    operation. No progress and no operation of its own; a pass that grew it, or after which it is of no use, says so
    (`PassFinished.timesChanged` → `TimeSummaryChanged`, however it ended: the File Info page shows the range anew); a
    summary that can't grow stops being built, only a lost file fails the pass. It is read for the order of the times
    (`time_search.TimeOrderReader`, the menu of the order below), by the MCP tool run_script with its lease
    (`InvestigationLogs.lease`), and by the File Info page, the time range of the log, `AppSession.timeRangeJson`,
    and whether its times go in order, both by `time_search.timeFactsOf` (`FactsBy`: what it reads) in one read of the
    records after the blocks (`TimeSearch.extent` with `inOrder`: exact while the summary covers the log; by the blocks
    alone, while it loads, only a record that goes back is told, and a lost source's blocks are all there is). The
    times come from `Records.timeOf` over `TimedFormat.timeOf`: short readers of the time alone (`dltTimeOf` reads a
    storage header of version 1 in place; logcat threadtime its head, `readThreadtimeHead`), held to the time `decode`
    gives by the tests of the contract (`formats/registry` `timedSamples`, `Records.timeOf` against `decode`). A reader
    reads the records after the blocks by their time alone (`domain/time_search.summaryTail`, past it a sample and
    decoding).
  - the count of the records for the statistics of the File Info page, by level and by the values of the columns a format marks
    `ColumnInfo.inStatistics` (the ECU, the app and the type of DLT) (`LogIndex.countStatistics`, `domain/index/statistics_counts`): a pass of its own, once
    wanted (`Document.wantStatistics`: the File Info page is shown, as the count decodes the whole log) and nothing
    else is behind (the views, the order, the time summary), so it never holds a load or a filter; in portions
    (`statisticsPortion`), told by `PassFinished.statisticsChanged` → `LogStatisticsChanged`, without an operation; the source is polled between them
    (`LogDocument.startPassIfBehind`, `statisticsOnlyBehind`). What was counted stays when no longer wanted. The levels and the values are of the same
    records always: one `StatisticsCounts`, read by one call (`Document.statistics`), every value of a column told (`ColumnCounts`): the few named on the page are chosen by `ui/log_statistics_json`. A block counts into a `StatisticsTally` (a `KeyTable` a
    column); the sum knows at most `maxValues` values a column, each by a number, the records of the rest counted with no name. Of
    a stream the counts are kept by spans of records too, arrays by those numbers with no names of their own, so a trim takes whole
    spans out and frees the numbers of the values gone; a file lets nothing go and keeps none. No value is a value too, told by
    `log_core/value_presence`, for the count and the filter alike. Another format counts anew (`LogStatistics.State`: `counting` till every record was
    counted once by the format, `catchingUp` as the log grows after that);
  - the order stage, a sort by time (`LogIndex.orderPass`, over `orderViews` of `time_sort_run`: `sortByTime` of
    `time_sort`, then the indexes translated into the new ranks, `ViewIndexes.translateInto`, off the lock): once
    asked (`Document.startTimeSort` / `showFileOrder`, `LogDocument` → `OrderRequest` (`domain/order_request`) → `LogIndex.wantOrder`
    between passes), in a pass of its
    own (`buildsOrderOnly`, `PassNow.order`), after the views have nothing left
    (`viewsBehind`) and the time summary covers their full blocks (`timesBehind`; the summary may tell they go by time
    already, the sort takes the blocks known in order). The pass of the views builds the summary as its last stage, so
    it is behind them only after a pass cut amid it whose records came with no new byte (ranges closed, the end of the
    source): a pass of the time summary goes first then (`LogIndex.wantOrder`). A sort asked while a pass runs, the one of the load building the summary of its
    last part too, waits for its end (`OrderWait.otherPass`).
    It runs no operation and is not stopped by a cancel of the pass: what is
    asked meanwhile (a filter, a search, an anchor) waits for its end and runs over the new order; only
    `cancelOrder`, a lost file, closing and `Records.yields` stop it (`Records.givesUp`). The order and the indexes
    are shown at once under the mutex (`ViewIndexes.exchange`), the old ones let go after it; the document tells
    `OrderReplaced` (a new `dataVersion` of both views, marked by its `reordering` (`ui/reordering`): the tables keep their place, `.ai/knowledge/ui.md`) if the rows moved (not for records in order already, nor back
    from them) and `OrderChangeEnded`, the state is `orderState` (JSON `ui/order_json`; the script hears the end
    as `onOrderChangeEnded`). Another order shown or asked, or another reason why none is offered, is `OrderStateChanged`,
    whatever caused it: `LogDocument` compares them with what it told last at the end of every `dispatchEvents` and as a change
    is asked or cancelled (`tellOrderState`, over `domain/shown_order.ShownOrder`). Its `shown` follows the index only once the
    rows are told replaced (the index switches on its thread before the end of its pass is dispatched).
    `time_search.TimeOrderReader` keeps what it read, so a log being written has only its new records read, those of a pass
    still running too. Not for a stream (its ring trims), a format without a Time column (`noTimeColumn`),
    nor a log of no time (`noTimeRead`: the time summary tells it, `TimeOrder.noTime`, or a sort found none,
    `OrderChangeEnd.noTimes`, until it has more records), nor records the time summary tells go by time already
    (`OrderUnavailable.alreadyByTime`; both by `time_search.TimeOrderReader`: exact while the summary covers their full
    blocks, the records after them read; both items of the menu off; a sort asked still, from a menu opened before,
    ends at once, `inOrder` or `noTimes`, `OrderRequest.endedAtOnce`). A sort of
    records in order already ends `inOrder` (not shown: the order is the identity, nothing translated, the views stay
    in the order of the file and the records added to a file being written are shown at once; the window says so, the
    progress ends whole: `sortByTime` counts the merge it needs not); records added while sorted join the
    order as above (`LogIndex.growOrder`). The order
    and the buffers of the sort are of `utils/big_memory` (`bigAlloc`: pages of their own from 1 MB, a trial
    value), which go back to the system once freed: malloc keeps what it freed (macOS keeps even a block of
    128 MB), which the process would count as its own.
- The offset index grows over `utils/chunked_array` (`domain/index/`):
  - it grows by chunks (mmap / VirtualAlloc, the pages of `utils/big_memory`) up to 2^32 entries;
  - entries never move, which is what lets the indexing thread read the offset index without
    the mutex while the UI thread reads under it;
  - its head may be let go (`releaseBefore`, whole chunks), the numbers of the entries left
    staying: only a ring's trim does, while the readers that hold the log read the entries after
    the cut (the chunk of the cut stays; `first` is read by them only in the asserts of a debug build);
  - the filter and search indexes (`FilterIndex`, `SearchIndex`) are `utils/sorted_numbers`
    (`SortedNumbers`): the ranks of the records found (their places in the order shown: their numbers in the order of the file), in buckets of 65 536, each a sorted
    array of their lower 16 bits (2 bytes a record) up to `arrayLimit` and a bitmap of 8 KB past
    it, never back. A change may move what a bucket holds: another thread reads them only under
    the mutex of `LogIndex`, or while nothing writes them (the blocks of the search stage read the
    filter index, which only the stages done before it, the order's growth and the filter's, the pass of the
    order, `exchange`, and anchors with no pass running write). The n-th number is a search (`opIndex`), a step from where a `SortedNumbers.Cursor` read last (each view keeps
    one in `ViewIndexes`, so the table's rows read one after another are cheap; reading a row moves it,
    a write: `mainRecordAt` / `searchRecordAt` only under the mutex, even with no writer): a scan over the rows of a view reads them a
    run at a time (`ViewIndexes.mainRecordsAt`, `copyTo`; the `recordsOf` form of `scanMatches`
    and `eachDecoded`), and whether a record is found is a bit (`positionOf`). Their head is let
    go by whole buckets, the positions staying;
  - the offset index (`OffsetIndex` = `CompactOffsets`, `offset_index`) is an array of
    `OffsetIndexItem` to `RecordStore`, 4 bytes a record inside: blocks of 4096 records keep
    their first offset once (`_bases`), a record its distance from it in 30 bits, the joined
    bit and a far bit; a record over 1 GB past its block's start keeps its full offset in
    `_far` and its place there. An append writes the far offsets and the block starts first
    and the records last, at once: a failed one changes nothing a reader sees, and a block
    start it left is replaced. At most `maxAppend` records an append (a bunch). A template,
    so that reads are inlined into `record_store`.
- `scanRecords` can resume and leaves an incomplete last record for a later call, unless
  `final_` (the source ended: `ByteSource.State.ended`): a growing file and a stream rely on
  it, so keep that contract.
- The view status shown to the user comes from the state machines `ui/main_view_fsm` and
  `ui/search_view_fsm` (on `utils/fsm`), free of Sciter so they can be unit-tested.
- The rows of a view while it grows, `dataVersion`, anchors and the head of a stream:
  `architecture.md`, Views and Their Rows.

## Archives

An archive is a folder in a path: `/logs/bundle.zip/dir/trace.dlt` is one string in the recent
list, on the command line and for MCP (`utils/archive/archive_path`: split at the first existing
file up the path; a file has no files under it, so no path is both). A gz is its one file, by its
own path, its format told by the name of its log (`withoutGz`: `trace.dlt.gz`). Read by zlib only
(`etc.c.zlib`): zip (stored, deflate, zip64), tar (ustar, GNU long names, pax), tar.gz, gz
(`utils/archive/`: knows nothing of logs; the metadata macOS puts in archives, the "._" files and
the folder "__MACOSX", is no file). Which kinds hold files and which is one file: `holdsFiles`,
the one place. The tests make their archives with `utils/archive/samples`.

- Where a path is a file of the disk, it is that of its archive (`diskFileOf`): whether it is
  there (`sourceExists`, the recent list), the folder shown (`AppSession.showInFolder`), the size
  and time `ui/detected_formats` keeps its detection by. That detection reads the head of the file
  unpacked only where it is cheap (`cheapMemberHead`: zip, tar, gz; not a file of a tar.gz, which
  would be unpacked up to it on the window's thread): nothing is marked then.

- MCP: `openLog` takes a file of an archive by its path in it, checks it is there by its archive
  (`InvestigationLogs.open`), and refuses an archive that holds files with the way to write a path in it;
  a file not in the archive opens and fails to load, as in the window. A finding is stamped by the
  archive (`log_core/stream_address.sourceStamp`, the window's jump too): a change of any file of
  the archive counts as a change of each.

- Opening a file of an archive is loading it: `log_core/archive_source.ArchiveSource` unpacks it on
  a thread of its own into an `AnonFile` (in `sourceTempFolder()`), the reader maps it (see the Windows item below).
  Its state is `filling` till the thread is done (`ByteSource.State.filling`, `expected`: the
  size of the file), so the load of the index goes on till it ended and its progress is of the
  whole file (`LogIndex`: `loadReached`, the pass keeps `loading` while the source fills). The filter
  and the search asked meanwhile end with the load too, not with the pass that caught up
  (`LogDocument.passFinished`, `applyPending`): a view told ready counts no more rows of a load; a file
  that couldn't be unpacked to its end ends with `State.failure`, which fails the load with it
  (the tab: "Failed to load the file" and why). Nothing else changes for a source that doesn't fill.
  The thread (`Unpacking`) is asked to stop where it unpacks and where it looks for the file in the
  archive (`memberStream`'s `stopped`, every MB gone past, unpacked: a file packed to almost nothing
  too): a close doesn't wait a tar.gz read to its file.
  A source that fills is shared as a stream is (`SharedSource`, `LogDocument.reopenedOver`): its
  first bytes telling another format, or Open as, open it anew over the bytes unpacked; Retry
  unpacks it again.
- A file of a zip (`utils/archive/zip`) and of a gz (`utils/archive/archive`, `CheckedGz`) is checked by its CRC-32 at its
  end: the read after its last byte throws `ArchiveSumDiffers`. That is no failure: the source ends with all its bytes and `State.damaged`, the log loads whole,
  and `DocumentState.damaged` tells it to the window (a strip under the main table till closed, `DocumentPane.showDamage`;
  a line of File Info, `damageText`) and to MCP. The first bytes read for the list of an archive aren't judged
  (`readHead`). Bytes that can't be unpacked fail the load: the status view covers
  the table. Its size told wrong is no damage: some archivers of a zip tell one over 4 GB modulo that; of a gz zlib compares
  the length after the sum agreed, so the bytes are those archived.
  Of a gz zlib checks the sum of each gzip member, and tells one that differs from other damage by its message only
  (`InflateStream.endOf`); `InflateStream` goes on to the next member and keeps it (`sumDiffers`), its end is as any other: the
  reader of a tar under it is told of no sum. The sum of a tar.gz is of the whole archive, which isn't unpacked past the file
  opened: the file is damaged only by a sum met by its end, of an archive of several gzip members (`CheckedGz`), though the
  damage may be in a file before. A sum that differs with
  bytes after it that are no member fails the load: the deflate may have ended too early, a part of the file not given.
- A name of a member that is no UTF-8 is read as one of the code page 866 (`utils/archive/member_name`):
  a guess for the letters, but no two such names become one, so the path shown finds the file again.
- On Windows a file that grows after it was mapped is read into private memory, at most 16 MB a
  poll (`MappedFile.grow`, `readPerGrow`). So the thread sets the temporary file to the size the
  archive tells (`AnonFile.setSize`, in whole 64K pieces: a hole, the file is sparse) before it
  writes, and `ArchiveSource` maps it in the first poll after that (`Unpacking.sized`), the whole
  of it a view of the file; `data()` is what is written (`min` of the mapping and `written`),
  zeros past it. Till then `data()` is empty; a mapping that fails ends the source with why. A
  size the bytes of the file can't hold (`plausibleSize` in `memberStream`: of a zip more than
  deflate makes of its own compressed bytes, or than they are if stored; more than a tar has)
  isn't told: the file then grows as it is written, as one of a gz of 4 GB or more may (its
  trailer tells the size modulo 4 GB) or one the archive told too small. A mapping that can't
  grow to what was written (no room: `cantTakeRest`) ends the source with what it took and why.
- What reads an archive checks its mapping after reading (`MappedFile.lost`): a disk gone gives
  zeros, which are no file's bytes. The thread of `ArchiveSource` then ends with
  `archiveGone()`, so do `openableMembers` and `cheapMemberHead`.
- `archiveKindAt` reads only a regular file: a pipe or a device given as a path would hold the UI
  thread (`AppSession.openFile` asks it of every path). Of a name of a volume it lists the folder
  (`volumesOf`), on the UI thread too: the names only, a stat only of those of its stem. An open
  lists it a few times (`mainPathOf`, `archiveKindAt`, `MappedVolumes`): not cached.
- An archive cut into volumes is read as one (`utils/archive/volumes`): `x.z01…` with `x.zip` last
  (a zip of volumes: `PK\x07\x08` first, the offsets in their volume with its number), and `.001…`
  (numbers of one width, at least two digits, from 0 or 1, one of them led by a zero) or `.aa…`
  (2 to 4 lowercase letters) after `.zip`, `.tar`, `.tar.gz`, `.tgz`, `.gz` (one file cut anywhere,
  a zip too: its offsets of the whole). `app.log.1`, `x.gz.1`, `trace.dlt.001` are no volumes, nor
  a file alone past the first (`x.tar.gz.ab`). `volumesOf` finds the set by any of them from the
  names of its folder, and the first missing (a `.zip` lists it only beside a `.z01` or if it
  starts no zip; a `.zip` that is no regular file is never opened to look); `archiveKindAt` is the kind its first volume starts,
  or by the name if one is missing (the open then names it). `MappedVolumes` maps every volume
  (`MappedFile.fixed`: no room to grow, no descriptor kept on Posix; at most `maxVolumes`), once for
  all that read the archive at once (counted holders; shared only while every volume is still the
  file mapped: path, the file itself on Posix, size, time written), all of them read as one by `VolumeSet`
  (`utils/archive/volume_set`): what reads an archive takes a `VolumeSet` (`eachMember`,
  `memberStream`, `zipEntries`; one slice is a set of one). Its bytes are never copied whole: a
  stream reads the parts of the volumes one after another (`VolumeSet.slices`, `SliceStream`,
  `InflateStream`), only a header across two volumes is a copy (`bytesAt`, at most `maxCopied`).
  `lost` is of every volume. Every volume takes a slot of the fault handler (`maxSlots`, shared with
  the open logs; none left is a `TrTextException`): `Unpacking` lets its volumes go once it
  unpacked, `cheapMemberHead` maps none of a tar.gz. A set cut short (`ArchiveEndsTooEarly`, no end
  record of a zip) is told as its last volume may be missing; a zip of volumes with fewer than its
  end record counts, by both numbers.
- An archive of volumes is known by one path, of any of them (`mainPathOf`, in `AppSession.open`):
  its first volume, of a set of .z01 its `.zip` (the last one on the disk); the path chosen if that
  one is missing (the open names it). In the recent list, a tab, a path in one
  (x.zip.001/dir/a.log), and so `diskFileOf`. The name of the log of a gz of
  volumes is without the number (`withoutGz`: `trace.dlt.gz.002` → `trace.dlt`).
- The script keeps the archives it lists by the path the backend lists them by (`openFile`'s
  `{listing, archive}`, `OpenResult.archive`: its first volume, whichever was opened), not by the
  file URL a dialog gives: `onArchiveListed` tells that path.
- Opening an archive of files (zip, tar, tar.gz): `AppSession.open` answers `listing` and lists it
  in the background (`ui/archive_listings`, one at a time; `domain/archive_members.openableMembers`:
  the first 64 KB of each file through `detectFormat`, in memory). The script is told by
  `onArchiveListed`: the paths to open, cancelled, or a failure as of a file that can't be opened
  (the archive then in the recent list with why). `archiveListing(path)` answers how far it got
  for the window of progress, which asks itself: a modal dialog holds the news. The files listed
  are opened as the archive was: in the format picked for it (Open as), or each as it was last time
  (`resources/archive-open.js`).
- Opening an archive itself through `openByteSource` (MCP, a path given) refuses it with
  "{path} is an archive: open a file in it".
