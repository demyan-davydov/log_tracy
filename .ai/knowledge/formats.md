# Formats and Records

## Formats and Detection

- The formats supported now and the ones planned: `docs/formats.md`. Keep it up to date when
  a format or a variant is added.
- `formats/registry.detectFormat` asks the `FormatDetector`s in turn for a score on the first 64 KB
  (the columns of custom text are not guessed once a format knows the lines) and picks the best (in UTF-8: see Text Formats for UTF-16).
- Plain text is the low-score fallback; data no detector accepts is refused.
- Custom text (`formats/custom_text/format`) stands between: over plain text, under every format that knows
  its lines. Its columns are not known beforehand: a template of the lines (`line_template`: its language and
  the split of a line), guessed from the first lines (`template_guess`) by a `TemplateDetector`, is
  `Detection.lineTemplate`, then `FormatChoice.lineTemplate`: the log opens with the same columns again.
  `createBy` refuses a template the lines are not written by any more (the format is detected anew), and a
  log with no columns when the format is picked by hand. Its columns belong to the format object;
  `formatColumns` of its id gives the message only. The kind of its time is in the template
  (`{time:ymd:absolute}`): a Time column has one kind. So is what follows the time after a space (`line_time.TimeTail`: a zone, AM/PM
  `:12h`, a year), read only if most lines have it: else it is of the message; and `:comma`, a comma after the seconds that begins the next
  cell, not a fraction. Plain text and columns told by few lines are a guess, told
  again as more come (`registry.linesToTell`, which asks the `TemplateDetector`s; `architecture-indexing.md`, `BetterFormatFound`). A time of day alone is `TimeKind.LocalNoDate`:
  the format tells it as written, the store adds its day, and its year to a date with no year (`domain/index/counted_periods`).
- A `.dlt` extension alone only decides for binary data.
- A format picked by hand (Open as) is made by `formats/registry.choiceFor(id, path, data)`:
  the variant its detector reads in the data (its first variant when it reads none) and the
  UTF-16 encoding when the data is that and the format is a text one. Unlike a saved choice,
  it is never detected again if it fails (`LogDocument`, `ChoiceOrigin.picked`).
- What a file's head tells for "Open as" is `registry.detectedFormatOf(path, head)` (pure, of the
  bytes): the id detection would pick (`detectedFormatId`) and the formats that can't open the
  file (`unfit`); the pages that mark it (the lists of "Open as") ask `ui/detected_formats`, which reads
  the head of a regular file once while its size and time of change stay.
- A recent file remembers the format it was opened with (`FormatChoice`: `FormatInfo.id`, the
  variant, the text encoding, the template of the lines (custom text) and the file of descriptions; the descriptions are taken apart
  from `createFormat` and detection, by the document, and dropped for a format of none) and opens in it again through `createFormat`, without
  detection; a file with no saved format, one this build can't create (unknown id, invalid
  variant), whose data is not in the saved encoding (a UTF-16 mark or look)
  or whose lines are not written by the saved template is detected. The variant of a text format remembered is told again by the
  lines (`ChoiceOrigin.remembered`, `registry.withVariantOf`): the file may have been written anew, or remembered by a
  build of other variants; that of a binary one stays, it splits the records (`variantByLines`); two
  choices of a text format are compared without it (`inVariantOf`: a held document to join, the tab of a finding). A document opened anew
  (Retry) and a finding's keep the variant they had: their record numbers are of it. A new variant goes last in its enum: the settings keep the number.
  Never change a format's `id`: settings refer to it.
- A format tells its own `FormatInfo` (`LogFormat.info`, `Document.formatInfo`): what keys
  the column layouts (with the columns, where each log tells them: `columnsByLog`, `layoutKey`) and the filter files of a document, also of one made from a `ByteSource`
  with no `FormatChoice`. `FormatChoice` is only how to open a file the same way again.
- A format instance is created per document (it may hold a variant) and must stay immutable:
  the UI thread, the indexing thread (`scanRecords`) and the threads of a filter or a search
  call it concurrently. A document may replace its format by another instance of the same
  records (`Document.loadDescriptions`); the instance itself never changes.
- What a change of the format choice asks of a document is told by the choices, not the
  format objects (`log_core/log_format.formatChangeOf`): the id, variant, encoding and template of lines decide
  the records (`FormatChange.records`: the file read anew), the descriptions only the
  decoding (`FormatChange.decoding`: `Document.loadDescriptions`). No format knows another; a format that
  takes descriptions must keep its records, parts and transfers the same whatever they are.
- A format may decode by a file of descriptions (`FormatChoice.descriptions`: a FIBEX of DLT
  messages and SOME/IP services for DLT, of SOME/IP services for pcap):
  `formats/registry.takesDescriptions` and `withDescriptions` are what the other packages ask,
  never a cast to the concrete format; `formats/dlt/format.takesFibex`/`withFibex` and
  `formats/pcap/format.takesServices`/`withServices` behind them. Each format gets only its
  part: no type holds both, and no format knows another's. `formats/descriptions`
  (`readDescriptionFiles`) walks a file or the `*.xml` of a folder, reading each file once and
  giving its text to independent readers (`formats/dlt/fibex.FibexReader`,
  `formats/someip/services_fibex.SomeipServicesReader`; what they share of XML is
  `formats/fibex_xml`); a file of nothing the format decodes by is refused. A file of a folder that can't be read
  is left out and told (`DescriptionsState.leftOut` beside `taken`; `problem` is only of what couldn't be read), so a
  reader keeps nothing of a text it refuses: it reads a file into drafts of its own and adds them once it is read whole.
  `withDescriptions` reads the file on the caller's thread and may be stopped (its `stop`,
  asked between the files of a folder and every few thousand XML entities: null then). A
  document reads them on a thread of its own (`Document.loadDescriptions`): opened with a
  choice of descriptions, it opens at once and takes them once read, or tells why they can't
  be (`Document.descriptions`), the choice kept.
- `formats/registry.formatColumns` gives the columns of all variants of a format (a column
  layout is one per format id); of custom text Payload only, each log tells its own (`layoutKey`).
- A format with a Time column is a `TimedFormat` (`log_core/log_format`): `timeOf` tells the
  time of a record found by `scanRecords` without decoding it, exactly what `decode` puts into
  `timeNs` and `timeKind` (false: none). The index asks it of every record of a file as it loads
  them, in parallel, the last stage of its pass (`.ai/knowledge/architecture-indexing.md`): keep it
  cheap, a short reader of the time (`dltTimeOf` reads a storage header in place, logcat the head of a line). A joined message (`PartedFormat`) has the time of its
  first part. The `timeKind` of the Time column is that of the times of its records: a time of
  another kind is none to all that reads the log by time (`TimeColumn.timeOf`), with no error, so
  lines whose times differ in kind are variants of the format (`LogcatFormat.Variant`: with a
  year and without; `SyslogFormat.Kind`: ISO with a zone and without), the detector picks that of most lines. A format without a Time column may be one too (every text format is): it is
  asked nothing. There is no fallback
  through `decode`: the contract test of `formats/registry` takes a sample of every detector
  and variant with a Time column (no sample, or no `TimedFormat`, fails it), its text ones in
  UTF-16 too, and compares `timeOf` with `decode` record by record; another one has every line of the text samples detected
  alone and fails if the Time column is not of the kind of its time. A format that takes
  descriptions keeps the times of its records (`formatChangeOf`, `withDescriptions`).

Adding a format, step by step: `.ai/workflows/add-format.md`.

## LogMessage

- `LogMessage!wchar` (`log_core/log_message`) is the format-neutral record:
  - a core: `timeNs` with its `TimeKind`, `level`, `payload`;
  - up to 8 fields by index, each a text or a number, with `hasField` telling whether the
    record has it.
- All texts live in one reused buffer whose size is derived from `maxRecordLength`, so
  decoding allocates nothing. A format joining the parts of a record may lay their bytes out in
  `LogMessage.scratch`, a second buffer allocated once, at its first use.
- A payload that does not fit the buffer (a hex dump of a large frame, SOME/IP values) ends
  with `…` (`PayloadBuilder.cutMark`): its room is kept from the start, `full()` counts it as
  taken, every append that loses bytes sets the mark, `storePayload` writes it once. Filters
  see it: a rule ending in `$` does not match a cut payload. Fields are cut without a mark;
  text formats never reach the end of the buffer.
- Pass a `LogMessage` by `ref`, never `out` (see `.ai/rules/d.md`).

## DLT

- Parser: `formats/dlt/parser`, headers `formats/dlt/protocol`, `formats/dlt/header_v2`.
- DLT fields are read through UFCS accessors in `formats/dlt/fields` (`msg.ecuId`,
  `msg.appId`, ...). UFCS accessors don't work through a pointer.
- The time of a record is decided in one place, `parser.recordTime`: the storage header, but a
  version 2 message with a UTC time of its own (not since startup, not zero) has that one; no
  storage header, only that. `parseDltItem` sets it, `dltTimeOf` reads it by the headers alone
  for `DltFormat.timeOf`, which doesn't call `recordAt`: the scan found the record sound, and
  `recordAt` would look for the next storage header in all of its payload again.
- The column `timestamp` (a `Duration` of 1/10 000 s) is the time since its ECU started:
  `TimeKind.SinceBoot` on a `Duration` column says so (`ColumnInfo.timeKind`: of a `Duration`,
  `None` or `SinceBoot`; `log_core/column_lookup.bootDurationColumn` finds it). Of each ECU its
  own, from 0 again after a restart.
- The column `type` (an `Enum`: LOG, APP, NW, CTRL) takes the names of the standard too (APP_TRACE, NW_TRACE,
  CONTROL): `ColumnInfo.aliases`, read by `rule_filter.labelIndex`; `DltFormat.typeColumn` gives it to `dlf`.
- The length of a record is decided in one place, `DltFormat.layoutOf`, for the scan and for
  `recordAt` alike (the index keeps offsets only): with storage headers a length too long is
  cut at the first storage header inside the record when none follows it (`cutAtNextHeader`,
  O(1) for a sound record).
  One that runs past the end of the data is waited for (still being written, or cut by the end of a window) unless
  the bytes prove its length broken (`endBeforeWholeRecord`): a verbose message all of whose arguments end before the
  first storage header inside it, and a whole record at that header or later. It ends at that header then, so a file's
  last 64 KB are not hidden by it. Any other message tells nothing of its size: a sound one may hold DLT records
  (a DLT file sent in the log). `recordAt` gives a record that goes on past the data up to the end of the data
  (the contract of `LogFormat.recordAt`): a row is read from the data up to the next record, where there is one
  (`Records.dataOf`). Two answers may differ by where the data given ended (accepted, `docs/backlog.md`): a length
  too long that ends right at a later header is trusted once its end is in the data.
- A message its writer cut into numbered parts (verbose, one string argument `k/n: `) is one
  record: `formats/dlt/parts` tells a part (`dltPartOf`) and decodes the parts as one
  (`parseDltParts`); `DltFormat` is a `PartedFormat` through them. So is a message its
  writer cut with no mark at its limit of 1024 or 1023 bytes of text: `parts.tellPiece` is
  that rule on the format's side (`dltPieceLimits`, a piece of a limit or up to 3 bytes
  under it, no line break at its end), `PartJoiner.piecesGoOn` on the joiner's (the next counter, the
  same level, `maxPieceGap`, the room left), `RecordPart.piece` carries it between them
  (`docs/stories/cut-pieces.md`). The joining itself is the
  index's (`.ai/knowledge/architecture-indexing.md`).
- A file sent in the log (the file transfer of DLT: FLST, FLDA, FLFI, FLER, verbose
  log messages whose first and last arguments are the marker) is told by
  `formats/dlt/file_transfer` (`dltTransferOf`); `DltFormat` is a `TransferringFormat`
  through it. Its `marksOf` walks the header once (`parser.findVerboseStart`, inlined for
  version 1 and by ref: a record is not cleared first) and takes one of the looks by the number of arguments,
  `dltMayBePartAt` (one) or `dltMayBeTransferAt` (three or more): it is asked of every record,
  measure a change of it (`bench --bench index`). The catalog is the index's; the story: `docs/stories/file-transfer.md`.
  `marksOf` and `transferOf` are asked at the read of a row of the table too (`Records.transferOf`, by `LogIndex` as it
  fetches an item): the Payload shows such a record as a glyph and a label (`docs/stories/file-transfer.md`), and the
  decode stays as it is.
- `DltDetector` has two variants (`DltDetector.Variant`): `storageHeader` (files) and
  `noStorageHeader` (streams: a DLT daemon over TCP, an ECU over UDP), which creates
  `DltFormat(false)`. Without storage headers the format can only trust the lengths, so the
  detector takes a chain of messages from offset 0, each where the length of the one before
  ends (`headerlessChain`), each read as the split into records reads it (`messageHeadOf`,
  `coversOf`, shared with `DltFormat.layoutOf`) and stricter (`evidenceOf`: a reserved MSTP or
  a flag version 2 doesn't have breaks the chain; an MTIN out of the range of its type, as some loggers send, an ID
  that is no text, a header of zeros go on but count for nothing). One whole message is enough: a stream document detects by its first bytes, and again
  while they come and no format reads them (a first message cut; `domain/first_bytes`,
  `architecture-indexing.md`). A format chosen for a source with no byte yet gets its variant by the first
  ones (`choiceFor(..., reads)`): another variant opens it anew. A chain of two or more messages up to the end of the head wins over a
  storage header found after "garbage" (one in a payload: a DLT file sent in the log) if the messages before that
  header are surely messages (`namedBeforeStored`: an ID of an ECU or an application in each), or if the records with
  storage headers up to the same end are no more than the chain (`storedChainToEnd`): the rest of a record cut at the
  start of a file may pass for two or three messages. Text never fits: UTF-8 has no zero byte, UTF-16 is told by
  `guessUtf16`.
- DLT records for unittests are built by `formats/dlt/testing_utils` (`BuildV1`, `BuildV2`,
  `buildDltMessage`, `VerboseArgs` for the arguments of a verbose record), also for the
  tests of other packages.
- A verbose network trace of kind SOME/IP or IPC whose two raw arguments are a prefix (IPv4
  address, port, protocol, direction, instance) and a SOME/IP message is one line
  `SOME/IP >> 10.0.0.1:30501 UDP inst 0x0001 Notification 0x007B.0x8005 ...`:
  `formats/dlt/network_trace` (`decodeNetworkTrace`, asked by `parser` for every verbose
  `NwTrace` of version 1 and 2 before its arguments; false, nothing appended, leaves them in
  hex: a prefix of another size or a message that doesn't fill its argument, so that no byte
  of a record is hidden). The SOME/IP message itself (RPC header, Service Discovery, magic cookies) is
  `formats/someip/message` (`appendSomeip`, `isSomeip`, `readSomeipHeader`), which knows
  nothing of DLT: the pcap format reuses it (`docs/stories/someip-in-dlt.md`).
- SOME/IP payloads by service descriptions (`docs/stories/someip-services.md`):
  `formats/someip/services` (the model: types by index, `SomeipServices.find` by service, major
  version and method, else of any version; `SomeipServicesBuilder.finish` marks a type that
  contains itself unsupported (Tarjan's components, linear) and an array of values that may take
  no bytes of no type, and sorts the elements of an enumeration by value, the members of a
  tagged structure and tagged parameters by Data ID, for a binary search),
  `formats/someip/services_fibex` (the FIBEX reader: XML into drafts),
  `formats/someip/services_drafts` (drafts into the model, references across the files of a
  folder resolved at `finish`), `formats/someip/payload` (`describedValues`: which parameters a
  message carries; `appendSomeipValues`: `{Name: value, ...}`, `@nogc`, cut by
  `maxSomeipDepth`, `maxSomeipValues` and a full line (`full` of the payload builder); length and
  type fields big-endian whatever the values are; `SomeipValue.alignment` makes the next value `?` rather than skips; what
  isn't decoded `?` and the rest after `+`; a tagged structure or tagged parameters (TLV) by
  `Decoder.tagged`, which also marks a member sent again `(repeated)` and a mandatory one not
  sent `(missing)` (`SomeipValue.optional`), a member of a length told by its tag by
  `Decoder.delimited`). The
  services are a parameter down to `appendSomeip`, never state; columns don't change with
  them (a name goes in the payload).
- `.dlf` filter files: `formats/dlt/dlf`. FIBEX (non-verbose): `formats/dlt/fibex`
  reads the descriptions (`FibexReader`, `Fibex.find`); a `DltFormat` created with a `Fibex`
  decodes non-verbose messages by it (`parser.decodeByFibex`); a `Fibex` is `immutable`
  once read (`docs/stories/fibex.md`).
- `test_data/` is ignored by git: real logs kept at hand and local samples of every format,
  FIBEX and filter files (its README says what each is): a fresh clone has none. Tests build
  their records instead; a whole log (big, broken on purpose) is written by the generator
  (below).

## Packet Captures (pcap, pcapng)

- Three layers: `formats/pcap/capture` (the containers: the settings of a head, the numbers of
  link types `linkTypeOf`, `scanCapture`, `captureRecordAt`, `readFrame` with the time in ns),
  `formats/net/packet` (a frame read layer by layer: link, VLAN, IPv4/IPv6, UDP/TCP;
  `putEndpoint`, `putProtocol`), `formats/someip/message`. `capture` knows only `LinkType` of
  `formats/net/packet`; `formats/net/packet` knows no container; `someip` knows neither. `formats/pcap/format`
  (`PcapFormat`, `PcapDetector`) puts them together. Text pieces go through
  `utils/short_line` (`ShortLine`, on the stack).
- What the head of a file tells that splits it (pcap or pcapng, byte order of pcap, the unit of
  time, the link type, whether the other interfaces of pcapng are like interface 0) is in the
  variant (`CaptureSettings.variant`, `settingsOf`, `allVariants`; the link has 4 bits). The
  interfaces of the head (`readInterfaces`, `InterfaceInfo`: link and its number, unit, `if_tsoffset`,
  snap length; of the first section, `maxInterfaces` at most) are held by `PcapFormat`, built
  in `create` (`FormatInfo.readsHead`): a frame of an interface in the table is read by it, of
  another as the variant tells (interface 0's link and unit if all are alike, else hex with
  `interface 1:` and no time). A link not read is named `link 147` in Proto. pcapng guesses
  the byte order of each block by its length and trailer, then its type (the bit of a local
  type left out), so a second section of another order is read; its interfaces are not: a frame
  of a later section is read by those of the first.
  `create` refuses a head of another variant (a file written anew) and works with an empty one
  (a stream); a reopened ring whose head is gone is refused too (`docs/backlog.md`).
- `scanCapture` gives control back after 1 MB of blocks that are no records (`maxSkipped`).
- Limits of length: a record (a pcap record, a packet block) at most `maxRecordSize` (16 MB),
  any other block of pcapng at most `maxBlockSize` (1 GB; it is only skipped). `readBlockHead`
  checks only the latter: the type is known once the byte order is; `recordOrBlock` the former.
- A record is a frame: several SOME/IP messages of one datagram or segment are one record (the
  first error, else the first that is not a magic cookie, in the columns; all in the payload in
  their order); no TCP reassembly (a format is
  immutable; the index keeps one offset per record).
- Reassembly: `PcapFormat` is a `PartedFormat` through `formats/pcap/reassembly`. A fragment of
  IP and a SOME/IP-TP segment (one segment in its datagram, header checked:
  `formats/someip/message`, `isSomeipSegment`, `someipSegmentOf`, `joinedSomeipHeader`) are byte
  ranges of a message (`RecordPart.isRange`; a key of 128 bits with the interface and VLAN): the
  first to come is the head, the others hidden. `PartJoiner` hands the ranges to `RangeJoiner`
  (`domain/index/range_joiner`, up to `RangeJoiner.maxOpen` messages open), which closes a message
  when its bytes came, or by `maxJoinedParts`, `RangeJoiner.maxWait` records, `RangeJoiner.maxGap`
  (capture time from the head), and, for a key that repeats (`RecordPart.rangeKeyRepeats`: TP), a
  second range at the start. A file never tells its end: a message holding its rows for a second the
  document gives up (`domain/held_wait`). `decodeParts` lays the ranges out in
  `LogMessage.scratch` and says what is missing (`[48 bytes, end missing]`, `[64 of 88 bytes]`). A
  lone head shows as its frame. TCP is not joined. `marksOf` is asked of every frame: it reads
  headers only (`frameAt`, `plainlyWhole`, `readIpLayer`); the first two repeat what the full
  reading does, kept the same by tests.
- Captures for the unittests: `formats/pcap/testing_utils` (headers, records, blocks),
  `formats/net/testing_utils` (Ethernet, IPv4/IPv6, UDP/TCP).

## The Log Generator

- `formats/generator/`: writes a log of a format (`dlt`, `dlt-v2`, `text`, `pcap`, `pcapng`), size and content,
  the same bytes for a seed (its own SplitMix64 `Rng`, not Phobos'). `content` gives the content
  of a record whatever the format and the options (`GenOptions`, the kinds of `Corruption`),
  `dlt` and `text` write it, `pcap` (`CaptureWriter`) sends it as SOME/IP messages of hosts over
  UDP and TCP (a record of the generator is a message, `GenStats.frames` the records of the capture;
  IP fragments, SOME/IP-TP segments, segments of the MSS, retransmissions, frames overtaken and
  ACKs as the options ask; no corruptions), `generator.generateLog` drives them and breaks records,
  `command_line` is the tool's options; `text_formats` writes lines of syslog (rsyslog's ISO) and logcat (threadtime
  with a year) from what a record holds, for makers of logs that simulate a system (the test logs of MCP,
  `docs/stories/mcp-eval.md`). The tool: `scripts/utils/gen_log.d`, built and run by
  `node scripts/build.mjs gen-log`.
- Its modules and the builders they use (`formats/dlt/testing_utils`, `formats/net/testing_utils`,
  `formats/pcap/testing_utils`, `formats/someip/testing_utils`) are under `version (unittest)` or
  `-d-version=LogGenerator`: not in the program. DLT records are built by the same `BuildV1`/`BuildV2`
  as the tests, frames and SOME/IP messages by the same builders as theirs.
- A new format of the generator: a writer module, its `GenFormat` and name, its corruptions in
  `corruptionsOf`, and the cases of the tests of `generator` (detected as its format, every
  record read).

## Text Formats

- `TextFormat` (`log_core/text/text_format`) is the line-based base: multiline records, the
  record length limit. The last record is given to read before its end is known (`shownEnd`, `UnfinishedRecordFormat`; UTF-16 likewise):
  a line with no line break yet once `columnsAreFinal` tells that nothing after it changes its columns (never for the access log, candump and
  Vector ASC, whose columns need the whole line; for custom text `LineTemplate.splitIsFinal`), a record of a multiline format, which the next line may
  go on with, up to its last whole line. A cut line whose columns are final also ends the record before it (`recordEnd`); another one waits, it
  may go on with that record. So `decodeText` takes the time, the level and the
  fields from the first line alone, the lines after it are of the payload. The contract test of `formats/registry` cuts the
  samples of `timedSamples` at every byte and compares the part with the whole record; a format whose lines wait for their end is named there in `waits` (one with no time, which has no such
  sample, calls `assertShownAsWhole` itself), and `linePieces` makes random lines of the others.
- Parsing helpers (numbers, times, dates) live in `log_core/text/text_parsing`.
- `TextFormat` is a `TimedFormat` once for all: `timeOf` gives the first line of a record (its
  continuation lines hold no time) to the format's `timeOfText`, abstract, so a format can't
  forget it. A format reads the time there as `decodeText` decides of the line: a line
  `decodeText` keeps as text has no time, one it takes has its time. A short reader may read less of the line
  (logcat reads its head and the end of its tag, not the message), never decide otherwise; a
  format of no time says so (`PlainTextFormat`). It is a `ScanTimedFormat` too (the scan gives the times of the records, for a
  log whose times have no date): a format whose `isRecordStart` reads the time overrides `readRecordStart`, to read it once. One
  whose dates have no year and whose `isRecordStart` reads nothing gives the bytes of the date (`givesDateKeys`,
  `DateKeysBy`; `DatedFormat`): the store reads the time only where they change. UTF-16 goes through `inEncoding` likewise.
- Text formats parse UTF-8 only. UTF-16 is read by `inEncoding` (`log_core/text/text_format`):
  a `LogFormat` over the text format that finds lines and records in UTF-16 (a line ends at
  the code unit U+000A, not at a `0x0A` byte) and gives `isRecordStart`/`readRecordStart`/`decodeText`/`timeOfText` their
  text converted to UTF-8 on the stack (`transcodeUtf16`, by `utils/utf`: a lone surrogate U+FFFD).
  A record's UTF-8 becomes the UTF-16 of `LogMessage` by `utils/utf` too: a byte that starts no
  character is one U+FFFD (not '?'), the byte after it read on its own. A UTF-16 record is cut at 2/3 of `maxRecordLength`
  bytes, so its UTF-8 fits the limit every format relies on.
- The encoding (`log_core/text_encoding`) is decided by `formats/registry`, not by the
  formats. The detectors see the data as it is and, for UTF-16, in UTF-8: with a UTF-16 byte
  order mark UTF-16 wins whenever a format reads it (else the data is read as it is: binary
  bytes may look like a mark); without one, UTF-16 is guessed (`guessUtf16`) and wins only
  over a weaker detection of the data as it is (none, or the `.dlt` extension hint). The detectors and `FormatDetector.create` then get
  the head converted to UTF-8 (`utf8Head`). `FormatChoice.encoding` keeps it, saved as
  `"encoding"` of a recent file.
- `std.datetime`'s `valid!"days"` halts the process on a month outside 1..12, even in release
  builds: check the month first.
