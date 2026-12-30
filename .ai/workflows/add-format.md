# Adding a Log Format

Background: `.ai/knowledge/formats.md`.

## Text Format

1. Tests first: sample lines in a unittest of the new module (decode, columns, detection
   score, multiline records if any).
2. Derive from `TextFormat` (`log_core/text/text_format`) and implement `decodeText`,
   `columns` and `name`. A line it can't parse goes to the payload as it is
   (`decodeAsPlainText`). Implement `isRecordStart` too if continuation lines are glued to
   their record: the time, the level and the fields are then of its first line, as the record is shown before its last lines
   come (`UnfinishedRecordFormat`). Implement `columnsAreFinal`, by which the last line is shown before its line break comes: true once
   nothing after the start of a line can change its columns, which is more than that it parses. If the columns need the whole line,
   say why in the comment of the module and name the format in `waits` of the test of `UnfinishedRecordFormat` in `formats/registry`, which
   goes over `timedSamples`; else add its lines to `linePieces` there. Parsing helpers: `log_core/text/text_parsing`. `scanRecords`, `recordAt`
   and `decode` are final: UTF-16 logs are read past them (`inEncoding`), and a format that
   doesn't derive from `TextFormat` gets no UTF-16.
   Implement `timeOfText` too (abstract): the time of a record by its first line, as
   `decodeText` decides of the line (a line it keeps as text has no time); read no more of the line than that
   decision needs: it is asked of every record of the load. A format of no time returns false.
3. One module in `formats/` (`formats/logcat.d`), or a package when it has several
   (`formats/syslog/`).
4. Declare the format's `FormatInfo`: a stable `id` (never changed later: settings refer to
   it), `name`, a three-letter `shortName` for the badge of a recent file. Return it from the
   detector's `info` and from the format's `info` (the same for every variant and encoding).
5. Add a `FormatDetector` (a score on the first 64 KB; plain text is the low-score fallback)
   and register it in `detectors()` of `formats/registry`. Add a registry test that a sample
   is detected as the new format and not as another. For a UTF-16 log `detect` and `create`
   get that head converted to UTF-8, without its byte order mark: other bytes and another
   length than the file's.
6. A column that needs a least width of its own gets it in `resources/table.css`, not in the
   format: the variable `--column-min-width-<format id>-<column id>`.
   A short title (`sId`, `DLC`) gets its full name in `hint` (`"Session ID"`); a title that says it
   all leaves it empty.
   A column of little use to most users is hidden until the user shows it: `shownByDefault: false`.
   The column of the app that wrote a record, if the format has one, is marked `isApp: true`: programs of MCP
   take it by `log.appColumn()`, and `changes()` keeps apart by it.
   A column whose values are worth a bar and a filter on the File Info page is marked `inStatistics: true`: Text or Enum, four of a
   format at most (`maxStatisticsColumns`), of a format with a Level column. If the format writes a text for a record without
   the value ("-"), the column says it by `noneText`: counted and hidden as no value.
7. Variants: the detector reports the variant, `createFormat` must refuse a variant the format
   doesn't have; `formatColumns` gives the columns of all variants. A `create` that reads more of
   the head than the variant says (only to decode, never to split the records) sets
   `FormatInfo.readsHead`: a file opened empty is opened anew once its first bytes come.
   A format decoded by a file of descriptions (a FIBEX) is composed by name in
   `withDescriptions` of `formats/registry`, next to `takesDescriptions`: a debug build asserts
   on one left out.
   A format whose columns each log tells has a `TemplateDetector` (`createBy`; `formats/custom_text`): the
   contract test of step 8 can't miss its sample, add it by hand. Its columns fill `ColumnInfo.lineStart`:
   without it a filter rule of one log is applied to another column of the same id in the next.
8. A variant with a Time column gets a sample in `timedSamples` of `formats/registry` (lines
   with a time, without one, of another kind): the contract test of `TimedFormat` fails
   without it. The `timeKind` of the column is that of the times of its records: a time of another kind is none to
   what reads the log by time, with no error. Lines whose times differ in kind are variants, told by most lines
   (`LogcatFormat.Variant`, `SyslogFormat.Kind`).
   Dates with no year (`TimeKind.LocalNoYear`): override `givesDateKeys` and mix in `DateKeysBy` (see `formats/logcat`), or
   every time is read as the log loads.
9. Update `docs/formats.md`.

## Binary Format

As above, deriving from `LogFormat` directly (`log_core/log_format`): split the bytes into
records (`scanRecords`, resumable, leaving an incomplete last record for a later call, and over
a window of the file: `from` near the start is the start of the file, nothing is seen further back than
`ScanWindow.lead`, see `.ai/rules/d.md`; add a log of the format to the corpus of `domain/index/scan_window`) and
decode one into a `LogMessage` without allocating. See `formats/dlt/` and `formats/can/`.
Where the payload costs much to decode, `decode` may leave it empty for a message with `needsPayload` false (a filter or a count that
reads none of it): the fields, the time and the level must be the same as with it, those read from the payload too. Test the two
against each other (`formats/dlt/parser`, `formats/dlt/parts`). `decodeParts` keeps to the same. A format that decodes it always is right too.
With a Time column it is a `TimedFormat` too: `timeOf` reads the time of a record the scan
found by its headers, the same rule as `decode` (one function for both, as
`formats/dlt/parser.recordTime`), and a sample in `timedSamples` of `formats/registry`. With times of a day and no date
(`TimeKind.LocalNoDate`) it must be a `ScanTimedFormat`, or its days are not counted; with
dates and no year (`LocalNoYear`) a `DatedFormat` that gives keys, or a `ScanTimedFormat`: the contract test fails.

## Messages Cut into Parts

When the writers of a format cut a long message into records of their own, the format also
implements `PartedFormat` (`log_core/log_format`): `marksOf` (of `MarkedFormat`, which it
extends) rules out most records by a few of their bytes, setting `RecordMark.part` only on
those that may be parts (asked of every record as the offset index grows, one look for all
the marks: keep it cheap), `partOf`
tells what a record it let through is as a part (the sender, its number and count, the
counter that comes next; or what it is as a piece of a text cut at a limit, `PieceKind`,
asked of every record while a cut one is open), and `decodeParts` decodes the parts as one record: the parts it
got, which may be fewer than the message has (a message closed before its last part came). The
index joins them (`domain/index/message_parts`, each record placed by `domain/index/part_joiner`);
the format knows nothing of the waiting. See
`formats/dlt/parts`.

## Files Sent in the Log

When the writers of a format send files as records (the file transfer of DLT), the
format also implements `TransferringFormat`: `marksOf` sets `RecordMark.transfer` on the
records that may be messages of a transfer, `transferOf` tells what one is (a start with the
file, a packet with its bytes, the end, an error). The index catalogs them
(`domain/index/transfers`). See `formats/dlt/file_transfer`; a format that is both shares one
look at the header in its `marksOf` (`DltFormat`).

## Checks

- The format instance is immutable after creation (UI and indexing threads call it).
- `LogMessage` is passed by `ref`, never `out`.
- `node scripts/build.mjs test` passes; ask the user to open a sample in the app.
