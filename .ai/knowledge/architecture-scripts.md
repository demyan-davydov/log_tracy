# Record Sets and Programs

Part of `.ai/knowledge/architecture.md` (the overview: data flow, packages, where to look). Here: `log_algebra` and `log_script`.

Kept elsewhere and binding here: a reader of records outside the window takes a lease
(`RecordsLease`) and folds on a pool of its own (`architecture-indexing.md`, Indexing and Threads).

- `log_algebra/`: the engine of the record sets (`docs/stories/record-sets.md`, being built
  by the stages of its plan): pure D, no JS, Sciter or MCP. Its values so far: `LogRef` (a
  document and its generation, no lease) and `LogReading` (with the length of the log then, its first record left
  (`first`: the head of a stream goes, `heldBy` cuts the numbers of a set by it), the
  clock of the log (a set keeps none: its numbers hold by any clock, and whatever reads a time
  asks the log for its clock now) and whether the log was growing),
  `numbers` (`RecordNumbers`, sorted and each once, written out or as runs (`Run`, counted:
  `at` and `rank` by a binary search; every record of a log is one run); `NumberCursor.advance`
  leaps by an exponential search; `unite`, `intersect`, `subtract`, `complement` take either
  form and give the lighter one; `cut`; a slice shares the array of its set), `spans` (`Span` of one log with its records as `first` and `length`,
  [first, first + length), so that a span of none can be written; `last()` and `records()` (a
  `utils/interval_set` `Interval`) are for a span with records, and the script's span has no `last`:
  one way to say it; and the parts its computation puts beside them: `SpanTime`, in the log's own time
  (no clock: put on the axis when compared; `known`), `Block` (`SpanStatus`, `depth` of a nested
  block; `Block.init` for a run by gaps); no key: `SpanSet` keeps the `Key` it was made by, nested
  spans apart and the reading of each of its logs (`withSpans`: some of its spans, its readings
  and key kept), `mergedIntervals` joins them), `table` (`Table` of typed `Field`s, a `Cell`
  may be a set, never spans (no operation gives a table of them: the variant made every cell
  224 bytes); `total`: the rows of the list it is a page of (`topMessages` with `from`), its own rows if it is no
  page, the answer of MCP says it; `TableBuilder`; immutable, as every value: it may go to another thread),
  `computed_records` (`ComputedRecords`: numbers with the reading of their log, of no clock, `bytes` its weight, `compacted` in memory of its own: a cut of a written-out set shares the array of the whole), `value`
  (`Value` = `Caveated!Datum`: one wrapper of caveats outside records, spans, windows of
  time, a table, a scalar; `Scalar` with `NoValue`, the null of a question that has no answer
  for the data; `toValue` makes one of what an operation gives: a `Nullable` without a value
  is `NoValue`; `Real`, a number with a fraction a program computed; `bytesOf`, `logsOf` (the
  `LogRef` of a set or a record, of the sets of a table; none for a value of its own and for
  windows, which are times), `readingsOf` (the snapshots of the records a value holds, none for windows:
  `run_script` notes those of what a field of the investigation read as it was kept, and names no range of a log past them,
  `mcp/tools/script_logs.keptRead`; a set kept with its query goes on with its log and bounds none),
  `compacted` of a value kept by a caller: sets, scalars, tables and windows, their sets compacted
  (`Table.bytes`), spans by `Span.sizeof` and their readings (an empty set of spans keeps the log
  it was found in: `SpanSet.of`), windows by their
  intervals and readings; `operations.rebound` of a table
  rebinds each set of its cells, of spans each reading like a set (generation, `mayGrow`:
  undecided, records gone from the head marked; the spans as they were, the operations cut what
  is gone)), `key` (`Key`: none, columns, or a group extracted from the opening and
  the closing record, checked when made; `compile` against a log's columns and clock → `CompiledKey`,
  the bytes of the key of a record as an opening and as a closing one, `log_core/column_key`: the
  values as cells show them, a time on the axis; two keys are one when their bytes are, a hash
  never their equality), `core_error` (`CoreError`; `CoreException` inside,
  made by `badArgument`, `internalFault`, `logClosed`, `cancelled`; `coreErrorOf` turns the
  errors of the layers below into one: a text for the window by the kind its caller gives, it
  may mean a wrong argument or a log no longer there); `log_ref.sharedReading` (the reading
  of a result of two values: one log, one generation, whatever their clocks and of none, the later
  first record and the shorter snapshot);
  `clock` (`LogClock`: how the time of a log is read, a `TimeKind`, none: as its time column;
  the offset to the common axis; checked; `aligned`: one log, or both UTC or checked; `zoned`, the
  clock of a zone given, `zoneMinutes` read back, `takesZone`: a log of UTC or a local time with a
  year);
  `caveats` (`Caveats`: logs related by clocks not aligned (`unaligned`), logs of a time since boot alone a window given
  was laid on (`givenSinceBoot`: each on its own, not related to another), a flag of days or years counted apart, a flag
  of records left undecided,
  logs whose head was gone (`trimmed`: every record of such a log, or a set that lost records since);
  `Caveated!T`, a value with its caveats beside it: what every operation of `operations`,
  `time_operations` and `span_operations` takes and gives (`Caveated!ComputedRecords`,
  `Caveated!SpanSet`, `Caveated!TimeWindows`, `Caveated!Table`),
  joining its operands' (the values themselves and `LogSource` know none; a set in a cell of a
  table has none: the table's cover it); the exact type of an operation says whether it always
  answers (`Caveated!Number`) or may have no value (`Caveated!(Nullable!RecordRef)` of `at`
  past the end, `rank` of a record not in the set)); `plus` of
  `clock`: times and durations added saturated; `clock.axisClock`: a clock read as the first Time
  column of a log (`LeasedLog`); `LogClock.bootTimeOnly` and `valueTime`: the one decision whether a
  time a value gives is on the axis of dates or since boot (a log whose time is since boot, no boot
  of its device given): `histogram`, `durations`, the start of a span in `spans.at(k)` and in the
  answer of MCP, the ends of windows in both (`TimeWindows.sinceBoot`: of the clocks that made them; a value for a
  program is made by `script_kinds.timeValue`, for an answer by `script_answer_kinds.shownTime`, spans and windows
  alike), `firstTimeUtc`, `timeExtentUtc` and `timeRange` of a program; `time_windows`
  (`TimeWindows`, a kind of `Value`: `TimeInterval`s of the common axis, joined where they
  overlap or touch; a program and the model see each as [from, end), `upTo` and `endOf` turn one
  into the other, `inOwnTime` lays them on a log's own time (an end of the axis stays an end of it), a window of `around` [t - before, t + after), one of a span ending a microsecond
  past its last record (`through`: a time the model sees and gives back as it is, on the grid of
  microseconds; the relations of spans keep a span from its first time to its last), with the
  readings of the logs that made them, by the clock they were made by: `within` refuses them,
  `logClosed`, once the clock of such a log changed: times found before a zone is given stay as
  they were; windows of a log no longer open are taken as they are, and of an open one only its
  clock is asked, `LogSources.outline`); `time_join` (`nearestOf`: the nearest records of a set at or before and at
  or after a time, a record not its own: neighbours, clock offsets, later ASOF); `log_source`
  (`LogSource`: reading, columns, `reclock` (its time read by another clock from then on: a zone
  given in the middle of a program), `scanTree` and `countTree` of a tree of sets (with a limit and a
  `Direction`, named by the operation of the script that scans; what the run has computed in a `TreeCache`);
  by time on the axis, the
  log's own time: `inTimes` (windows in order and apart, else `internalFault`), `timesOf`
  (`TimedRecord`), `group` (`RecordGroups`: one fold, keys told apart by their bytes in a
  `KeyTable` a block, merged in order into one: groups numbered by their first records, the cells
  of a key read back from its bytes after the fold (`cells.keyCells`) of the groups the caller
  chooses (`CelledGroups`: `changes` the messages of 3 records or more, `topMessages` none; null: all), the bytes
  of each key told (`RecordGroup.keyBytes`), with `GroupKeep.records` the
  group of each position of the set (`groupAt`, a `grouping.GroupMark` for no key or not decoded)
  in one array the blocks write at their positions (`foldRecordsAt`) and their merges renumber),
  `timeCounts` (`TimeCounts`: the records of a set a step of time from
  an origin, `utils/time_steps.stepOf`, by `foldTimes` into a `GroupTable`, no record decoded;
  those without a time a count), `rowsOf` (`RecordRow`: a row of cells a record of a set, made
  by a delegate on the threads of a fold from the record decoded, given in the order of the
  numbers), `placesOfKeys` (`KeyedPlaces` a key of a grouping, by its bytes as `keysAt` reads them: the records of the set
  of that key and the places of the templates of their texts summed up, `log_algebra/utils/place_values.MessagePlaces`,
  in one fold, a block finding the key of a record in a `KeyTable` of the keys asked, looked into from every thread;
  the first keys alone within a budget its caller gives, weighed as its growth is told, the last ones left out when
  the merges go past it, the first one kept whatever it takes; the text of a record is `column_key.messageText`, as
  for the key of a message), `keysAt` (`KeyAt`: the keys of some records by number, each read alone, the bytes
  read told as growth; one the log no longer holds, of no key or not decoded, not found), `inOrder` (by the time summary only), `edgeTime` (of the first or the last
  record of a set with a time: its runs by `TimeSearch.edgeTime`, written numbers one by one;
  the last below a record is `edgeTime` of `ComputedRecords.allBelow`), `timeExtent` (`TimeExtent`:
  the least and the most time of a set, exact: the whole blocks of the time summary within its runs
  by the summary (`TimeBlocks.wholeBlocks` and `extent`, however far behind it is: `time_search.blocksOf`),
  the positions around them (`summary_positions.PositionsLeft`, segments of the set's positions, its
  numbers not copied) in one `foldTimes`; with the reading it read: a record of a lost file read is
  `logClosed`, an answer by the blocks alone stands);
  `LogSources`: the logs of an evaluation by document), `evaluation` (`Evaluation`, the
  `LogSources` of one evaluation: each log leased once, when first asked for, by the caller's
  `LogOpener` (a lease with what of the time summary is built, its generation and the clock the
  caller keeps for the log, `OpenedLog`; it throws only a `CoreException`), held to `close()`
  by the owner
  of the evaluation: one snapshot per log for every operation until `release`, which lets every log go
  before a wait of the program (the next `of` reads it as it is by then; one read anew since is
  `logClosed`); before a lease a log is described once
  between releases (`LogDescriber`, `outline`), its clock may be given (`reclock`); `TestEvaluation` for the
  unittests), `leased_log` (`LeasedLog`: a `RecordsLease` taken with its generation by the
  caller, scanned by `scanMatches` (by time: `TimeSearch.spanRuns` and `foldTimes`, records of
  runs not sure checked by `timeOf`) on the `ScanResources` of an evaluation: a pool of its own (or `turns`: the scans of AI agents run in
  portions, each on the pool of its own turn of `mcp/agent_scans`; `utils/parallel_scan` `ScanTurns`/`Portions`),
  progress, cancel, and `grown`: the passes that build a value a record or a group (`group`,
  `timeCounts`, `timesOf`, `keyedTimesOf`, `mark`, `rowsOf`, `placesOfKeys`, `keysAt`) tell it their growth (`PassGrowth`:
  groups, rough bytes) after each block, on the thread of the pass, and stop as for a cancel on
  false; `group` tells too before the fold what it is about to take (4 bytes a record, `ofRecords`: the refusal
  then suggests `distinct()`) and after it the cells it is about to make (`cells.keyCellsWeight`): what the pass builds itself, not what its caller makes of it
  (the layout of `groupNumbers`, the rows of a table). The engine keeps no limit: the caller weighs the growth (`ScriptStop.grown`); a scan holds its own copy of the lease; a scan cut short is no error at
  its limit, `logClosed` for records lost or closing or the log let go by `close`, `roomNeeded` for a
  lease asked for its room (`Records.yields`), else `cancelled`), `predicate` (`Predicate`, a description: and, or, not over conditions
  (`ModelCondition`) and regexes of the portable dialect, checked when made and again by
  `compile`, which resolves it against a log's columns into `CompiledPredicate`, a
  `LogFilter`: the cheap checks first in and and in or), `record_node` (`RecordNode`: a set of records of
  one log described, not computed: leaves (every record of the log, of no snapshot; the numbers of a
  computed set, frozen, with its reading and caveats), `where`, and, or, minus, `range` (numbered
  [from, to)) and `sliceByCount` (`count` records by position, from its start or end: a barrier; `slice`
  over it by positions [from, to), as an array's). A node knows
  its log and generation only, so a tree runs on a later reading of its log and finds what was written
  since. A frozen set is a list of records and cuts nothing but itself: the reading of a tree goes as far
  as it can have records (`node_reading.readingOf`: and the less, or the more, minus the first side);
  `node_reading.caveatsOf` says what the operations over computed sets would have marked in the result, and the
  records gone of a frozen set asked as it is or cut. For a wait: a range of the set from the record waited from
  (never counted as built on it, run with `TreeCache.ofTail`, which computes no shared set whole),
  `node_reading.mayGain` and `RecordNode.sliced` (what can be waited for)) and the run of a tree: `node_scan` (`node_bind.bind` to the reading and the
  columns, a chain of `where` bound as one filter, then `scanNode` (all numbers, or the first or last few)
  and `countNode` over blocks of the numbers; the stretch the numbers of a tree can be in is run only),
  `node_plan` (a bound tree, `BoundNode`, planned once: the candidates, the numbers it can have by its sets
  alone, and the check of a candidate, one formula of its filters and of membership of sets; joins of one
  kind are one term and their sets one set) and `node_block` (a block computes its candidates and runs the
  check on each, `BlockRun`: a record is read only if no set rules it out, and decoded once, with its payload if
  one of the filters needs it (`Plan.needsPayload`), the bytes of the next candidates read ahead (`ReadAhead`) if the
  check reads each of them whatever it is told first, not if a set may tell it alone (`Plan.readsEveryCandidate`); of the filters
  of a join the one that settles it more often is run first; a check of one filter, or of a set or a filter,
  is a loop of its own). In `node_scan`
  `runNode` / `countRun` are what a run asks (the tree bound and what is computed apart decided by `node_bind`'s
  `Binder`; `node_scan.computed` computes it): a node more than one node was built on and a slice are
  computed first (the nodes are immutable; how many each is built on is `node_uses.NodeUses`, each edge counted
  once: of a program, every set it makes a value of, `ScriptRun.uses`, given to each `TreeCache` of the run, a node
  new to it counted in the memory of the program, `holdNodes`: the run keeps each to its end;
  otherwise the cache's own, of the trees it is asked about), once for the run (`TreeCache`, a module of its own, `log_algebra/tree_cache`, so that `log_source` passes it along without the engine; the sets it keeps, their room and the order they give way in are `kept_sets.KeptSets`), unless it reads records, is no slice and the whole tree
  can have a few records only (a sixteenth of the log at most, in all the trees the node is left in): then
  it stays in the tree, nothing of it cached; a node asked for a part of twice is computed whole; a set past
  the room of the cache (`TreeCache.allow`: what is left of the program's memory, the sets kept for asking again
  counted as room) is not kept and stays in the tree, but for the set asked whole; past the program's memory the
  sets kept for asking again are dropped (`TreeCache.shed`, but those lent to `snapshot()` and the one asked),
  so the cache never ends a program; one of no `where` that may have no room is not computed apart, nor is one
  built on several sets of no room one on another (`Binder.tries`); what a slice took is remembered for the
  one question (`NodeScanEnv`), in the cache's room or not; a
  tree of no `where` is told by its numbers, each node of it made once however many ways it is reached, no record
  read and no turn taken), `operations` (eager: run at once
  over computed values, what a script's set is once computed; no state of their own:
  `rebound` (a set kept from an earlier evaluation as this one reads its log: another generation
  is `logClosed`, another clock is none (a set keeps no clock), the records before the first left are cut and marked, undecided if the log may have
  grown past it), `all` (one run) asks the `LogSources` for the log it is given; the algebra of one log, `within`, `below` / `after` / `before`, slices and positions
  are pure; a set is a list: unite takes the longest snapshot of its operands, intersect the shortest,
  subtract the first one's; `unite` / `intersect` / `subtract` / `complement` of computed sets are under
  `version (unittest)`, for the tests alone: what the trees of `node_scan` are held to),
  `cells` (`columnFields`, `columnCells`: the values of the columns of a record as cells,
  `values.<id>` a field (`columnFieldPrefix`; a row of a program and of an answer has them under `values`, as a
  record: `columnOfField`; a row of one record, of `select` or `extract`, has its number under `number`: `recordNumberField`), typed by the kind of the column (a time since boot a duration), times on the axis by the clock, read back
  from the bytes of a key, `keyCells`: `column_key` is the one writer of values as shown), `grouping`
  (`Grouping`: by columns, a group of an expression (a `Key` in one role) or the template of the
  text with the columns of a sender `per`, checked when made; `compile` → `CompiledGrouping`:
  `keyOf`, the bytes of the key of a record, and the fields of its cells; `groupNumbers`, the
  records of every group laid out from the group of each position of a set and
  its numbers, one buffer, and `keylessNumbers`, pure),
  `aggregates` (`count` of records or spans, the log not read; `groupBy` / `distinct` by a
  `Grouping` (rows by first records, the records without a key a last row of no key; `distinct`
  keeps no records), `topMessages` (templates, the most or the least, ties by first records; a page of that ranked
  list, `TopPage`: from a rank, the rows within a budget, one at least, `Table.total` the messages in all; one path:
  the ranking of the set, a count, a first record and the bytes of the key a message (`RankedMessage`), found in a
  `log_algebra/message_ranks.MessageRankings` its caller gives (by the set, its reading, `log_ref.sameRecords`, what
  the texts of its log were read as, `LogSource.textsOf` its snapshot, and the digest of its
  numbers, `RecordNumbers.digest`: none of them held; `per` and the order) or counted as `distinct` counts, no record
  kept, no cell made, and kept there; then the page cut by the
  ranking to what is within the budget before a key is read, the keys of its messages read from their first records
  (`keysAt`), and a second pass, `placesOfKeys`, for the records of those messages and `filled` and `varying`: the
  values of their places put back, the places of many values, the last messages left out past the budget; the cells
  made of the keys of the rows kept. The script gives the page the bytes a pass may build, so that a page too big
  comes short, not refused. A ranking found whose first record of the page is gone (the head of a stream) is counted
  anew, once, as one counted whose first message is gone; the page ends before a message gone, so that `from` plus its
  rows is the next `from`; the weight of a row before its key is read is `log_source.keyedRecordsWeight`. MCP keeps one per
  investigation, `ScriptHost.ranks`, within a budget, the one asked for longest ago going first), `extract` (a row a record with the group found),
  `histogram` (steps of the axis from an origin, by `timeCounts` in the log's own time; of a log
  of a time since boot, the start of a step since boot, a duration, as `cells.columnFields`),
  `firstTime` / `lastTime` (`Nullable!Moment` by `edgeTime`), `timeExtent` (`MomentExtent`: the
  least and the most time by `LogSource.timeExtent`, and the records of the log read, [from, end)), `materialize` (a page by `sliceByCount`,
  read by `rowsOf`), `sortBy` (stable, no value last) and `slice` / `sliceByCount` of a table, in memory; no
  limit on an aggregate that needs every record: a cut one is a wrong answer),
  `utils/key_table` (`KeyTable`: keys by their bytes, exactly: the hash only picks a place;
  numbers from 0 in the order keys come, counts, first and last items (in order only when items
  come in order: `blocks` merges its two scans into one for the numbers); `merge` of a later part
  gives its numbers in this table; memory of its own, malloc, its bytes in an arena of blocks;
  the utilities of the engine only live in `log_algebra/utils/`), `log_algebra/utils/place_values`
  (`PlaceSummary`: the first 8 distinct values of a place of a template, their counts, the least and the
  most of numbers; `MessagePlaces`: the template of the first text cut at its places, the summaries,
  the texts of another count of places left out; blocks merged in order; `filled`, `varying`),
  `time_operations` (`range`, `window`, `around`, `within` of windows, `precededBy` /
  `followedBy` / `notPrecededBy` / `notFollowedBy` with `Verdict` and the undecided flag
  marked, `y` read only in the windows of `x` (`inTimes`) when `x` is small for it
  (`recordsAWindow`) and its log in order by the time summary, `clockOffsets` → `Caveated!Table` (the caveats of its operands, of its own only `datesCounted` (days or years counted from each log's first record): it is
  what aligns the clocks): times put on the common axis by the clocks of the
  evaluation, a record without a time in no result), `span_operations` (`blocks`, `gapRuns`,
  `unclosed` / `orphans` / `overLimit` / `atDepth`, `slice` / `sliceByCount`, `starts` / `ends`, `spanWindows` (the
  windows of time of spans; spans of a log without a Time column are refused, by the relations too, `timedReading`), `durations` (its start by `LogClock.valueTime`; the time of a span
  on the axis for the relations and the windows in one place, `axisTime`; the caveats
  of its spans; with the key of their set, its cells as groupBy has them, read by `rowsOf` from
  the first record of each span, of a closing alone by the closing expression),
  `overlapping` / `containing` / `during` (marked for each pair of their logs of clocks not aligned, none found too): a
  log scanned once into a small table of marked
  records, `LogSource.mark` (`MarkedRecords`: the filters that matched, the numbers of the keys
  in a `KeyTable` of the caller, the time, of the shorter reading; `blocks` marks its openings and
  closings in one scan with two filters: bit 1 and bit 2 of a row) or `keyedTimesOf` (the time and the number of the opening key of
  each record, keys numbered by first records: `gapRuns` by a key), the spans built by pure
  functions over the numbers of keys, their state in arrays by number: `blocks.pairBlocks` (by a
  stack a key; anomalies of the log are statuses, never errors), `gap_runs.gapRunsOf`,
  `span_relations` (sorted once and searched); `within` over a block takes all the records of
  its run, of other keys too: the records of its key are a `where` by the key's columns over
  it; "undecided" when the log may grow past the value, `log_ref.mayGrow`). `LogSource` grows
  by a method per kind of fold (`scanTree`, `countTree`, `inTimes`, `timesOf`, `mark`, `keyedTimesOf`, `group`,
  `timeCounts`, `rowsOf`, `placesOfKeys`, `keysAt`; `edgeTime`, `inOrder` and `timeExtent` by time), not one `fold`: a template fold
  doesn't go into an interface. Besides the folds, a rule over what its passes gave (`changes_news`) has
  `stopIfCancelled` (stopped as a cancel stops a pass) and `willBuild` (its room told before it builds it, as a
  pass tells its growth: refused, it stops as such a pass).
  `changes` (what started, stopped, changed of the messages of a set, silent, paused, restarted of its
  programs) combines folds rather than adding one: `group` by program and process and by template, both
  with `GroupKeep.records` (the program of a message by the position of its first record), and `timesOf`;
  what the passes gather is `changes_gathered` (`Gathered`: tallied, joined, walked; `Quiet`: the rule of
  `gap_runs` kept as it goes, a gap of its own a program; `ProgramTemplate`: a template of a program against the
  rest of it, the two-sample test), read by pure rules, a module each: `changes_news` (started, stopped; the
  others near a message by sorted edges, its kin worked out once in groups of templates a word apart (one
  sorted array of a hole a word, a group a run of it, a large group by its sorted edges), no pair of all the
  messages nor of a group weighed; `willBuild` before, `stopIfCancelled` as it goes), `changes_changed`, `changes_quiet`
  (silent, paused, restarted); `significance` and `pace` once, in `changes_gathered`. The strongest rows of started,
  stopped and changed get the records of their app beside the change (`changes_beside`, one more walk after the rules).
- The API of a program keeps one shape and one name for one thing (`docs/stories/top-messages-pages.md`): a range of
  `from`/`to` excludes `to`, of `first`/`last` has both (`Span {from, to}`, `TimeInterval {first, last}` of D too);
  the number of a record is `number` (a record, a row of one, an answer; `firstRecordNumber`, `lastRecordNumber` of a file
  sent); its old name `record` is an error of a record and of a row of `select`, `extract` or `r.row` (undefined of a copy
  of a row and of a file);
  intervals of records are pairs `[from, to)` as arrays (answers, `add_finding`, `recordsAt`, `tab(id).selected()`); the values
  of columns are under `values` (a record, a row of a table, an answer); a duration is named so (`durationMs`,
  `timeoutMs`) and given in milliseconds, in a condition too; an old name stays only as a form models write (`neq`,
  `gte`, `lte`), and a rename keeps its reason in a comment.
- `log_script/`: the programs of AI over the record sets (`docs/stories/scripts.md`, being
  built by its stages; `mcp/tools/run_script` calls it): pure D over `log_algebra` and QuickJS-NG (the DUB
  package `quickjs_ng`), no MCP, sessions or output. `script_run` (`runScript`: the body of a JS
  function on a thread and a runtime of its own, answering what it returns with the
  caveats of all it asked, or a `ScriptError`), `script_result` (`ScriptResult`: any structure of
  arrays and objects, its leaves values of the engine, texts and booleans; what is answered, kept
  and read back as a field of the investigation; its weight, logs and compaction; `packed`: a field keeps each array and
  object of plain values (`isPlain`: texts, booleans, null, numbers) as one node of JSON, `packedArray` or
  `packedObject`, written by `script_result` alone (the names in their order) and parsed by `script_kept`, never in
  an answer; a set that may gain records carries the
  query it was found by, `RecordNode.rebuiltWith` of its tree with the queries kept it was built on in place of their
  sets of the run), `script_return` (reads what the
  program returned into it before the program ends, its sets computed; refuses what can't be a
  result, with the path to it, and cycles; a field of the investigation by the same `Walk`, its own texts, `fieldResult`; the
  `Snapshot` of a field read, D values alone, that `unchanged` compares it with), `script_api` (what a program calls; a record set of a program is a
  `RecordNode`: a method that gives a set builds on it, one that gives a value runs it (`force` all of
  its records, `counted`, `recordAt`), `set.snapshot()` is the one way to fix it; a predicate is checked
  against the columns where it is written; a set returned is run before the program ends, under its
  limits; every call
  goes through `guarded`: a wrong argument may be caught by the program, any other error ends the
  run past every catch; the place of an error of an operation is moved to its call, `aimAtCall`:
  QuickJS places it on the last call among its arguments), `script_kinds` (the time, the record and the table of a program and the
  calls that give them, through the same `guarded`; `toJSON` of its classes: a time as UTC text, a
  record as `{log, record}`, a value of many records a wrong argument), `script_stop` (`ScriptStop`: the time and the cancel of a run, the room its logs
  need back (`roomWanted`, asked after the cancel: `ScriptLogs.yields` of `mcp/tools/script_logs`, any lease of the
  run whose ring of a stream asks its room, read without a lock from a snapshot), and the limits of
  the passes of the engine (`passGroups`, `passBytes` of `ScriptLimits`): `grown` past them stops
  the run for memory and keeps the growth for the error; for the scans of the evaluation too; `endProgram` when the program has ended: what renders its answer
  is stopped by a cancel only, a log of the answer by its own ring), `script_limits`, `script_error`. A stop is kept: the handler of
  the interrupt and `halted` ask for the next check (`JS_RequestInterruptPoll`), because a
  promise turns an interrupt into a rejection; the stop is looked at after the program too. A
  string of a program is measured before it is copied to D (`stringBytes`) and counted in
  `valueBytes`.
  The global `investigation` (`log_script/script_investigation`) is the investigation of the run: its fields those the host keeps
  (`ScriptHost.investigation`, `InvestigationHost`: delegates, `log_script` knows no store, MCP, session or version). A field is
  an accessor read once, as the program first asks (`readField`: it becomes a plain property, its `Snapshot` taken;
  the state of each field is D's, `FieldState`); what the program wrote is told at its end (`investigationWrites`, in
  `ScriptOutcome.writes`): a field assigned before it was read, one read that changed, one deleted or undefined; a
  value no field keeps refuses them all, the program still answering. A value kept is read as it was
  (`log_script/script_kept`, `keptNode`): a set is judged by the log of this run when read
  (`log_algebra/operations.rebound`, through the run's own evaluation: its lease, its generation); one that goes on
  with its log (`KeptQuery.grows`) is that set, its last record of then left out, united with its query from that record on
  (it may have got more text since, as an unfinished one does; `RecordNode.tailOf`:
  every `all` of the tree narrowed to them, and the numbers of every set found before, so a node built on twice reads
  them alone; made once a run,
  `KeptQueries`), or the query alone if it is cut by a slice; a set chosen by a condition (`node_reading.readsRecords`) that can
  gain no record is the list it was while its texts are read as then (`KeptQuery.texts` against `LogSource.textsOf` its snapshot,
  a `TextsRead`: the decoding, and where the text of the last record of the snapshot ended, told of every text
  format: 0 of a binary one, whose records are whole) and that record is whole (`LogSource.settled`: else its text may come while the program waits), and read as
  one that grows otherwise; so the numbers kept are of whole records, and only another decoding makes them wrong: any is
  found anew by its query once the log is decoded another way (descriptions given
  or let go), or was so while its program waited (`KeptQueries.outdated`, kept
  as `KeptQuery.outdated`); such a union stays in the tree, its other side
  shared in its place (`node_bind` `computedApart`: computed whole, the numbers kept would be copied), and its
  caveats are the query's, not those its program had; it may be `KeptQueries.steps` deeper than `setDepth`,
  a record by `operations.reboundRecord` (its generation; gone from the head: null, trimmed), a
  number, a time and a table of values as they were, a table of sets rebound set by set; the sets and tables it gives count in `valueBytes`.
  `set.slice(from, to)` pages a set, as an array's slice (below 0 from the end). Stage 4: `set.at(k)`, `set.select(columns)` (a
  table, `tableRows` rows at most, the log's columns at most; a time since boot a duration:
  `cells.columnFields`), `set.firstTimeUtc()` / `lastTimeUtc()` (a time
  of the axis, an object whose `valueOf` is milliseconds (`log_algebra/value.milliseconds`): `t2 - t1`; null for a log whose time is
  since boot alone), `set.timeExtentUtc()` (`{min, max, first, last}`: the least and the most time, exact, and
  the first and the last record of the log read, not of the set: what tells the model the log grew or lost
  its head; null for a log whose time is since boot alone), `firstBootMs()` / `lastBootMs()` (a plain number of a log of time
  since boot, or by its column of a time since boot: `log_core/column_lookup.bootDurationColumn`, the
  timestamp of DLT, read by a `where` of the column (and a slice for the first or the last) and one cell
  of `materialize`, no operation of its own; `timeRangeBootMs` likewise, [from, to), both bounds up to whole units of the column),
  `isTimeComparable(a, b)` (`log_algebra/clock.aligned`; `LogClock.utc`). Time slices given by
  two times (`timeRange`, `timeRangeBootMs`, `timeWindow`) and the windows
  of `around` are [from, to), and so are slices by record numbers (`records(from, to)`): one rule in the
  whole API. Lists of records, in and out (`add_finding`, `list_findings`, the intervals of a record set
  answered, "Selected:" of `list_tabs`), are `[1200, 1211), 1300` (`utils/interval_set`: an
  interval is written half-open, inside it stays closed; the dash, a lone `[a, b]` and a list in brackets
  are refused with the form to write; `add_finding` reads what models write: a pair `[a, b]` and a JSON
  array of pairs `[[a, b], ...]` as [a, b), as the data of the answers writes them and models copy them
  (`docs/stories/script-api.md`), and a text quoted once more: `mcp/tools/finding_tools.intervalText`). Names say it: `from`/`to` a half-open slice, `first`/`last`/`length` and
  `min`/`max` take their bounds in; only the bounds of a check of values (the filter's `range`,
  `col().range`) take both. The distance of `precededBy` and the like takes in its bound. A plain
  number or null made of a value hands its caveats to the run (`ScriptTally`). `script_logs`:
  `openLog(path[, format])` gives a log (`Log`, `JsLog`), not a set, once the host opened it
  (`ScriptHost.openLog`: its format detected, or the format of that id), `openLogById(id)` once the host took
  it (`ScriptHost.openLogById`: a tab of the user, a log of an investigation); a log is a value of the answer and of the
  fields of an investigation (`ScriptResult.Kind.log`, kept by its id). `script_tabs`: `tab(id)` (`JsTab`) reads a tab
  of the user through `TabHost` (`ScriptHost.tabs`): `filter()` the predicate of its rules
  (`Predicate.rules`, compiled as the window's filter by `ColumnFilter`), `selected()` and
  `anchored()` the intervals of the records selected and anchored as pairs [from, to) (`TabHost.selection`, `anchors`:
  `UserTabs.intervalsLimit` at most, `hasMore` past them), read once a run (`ScriptRun.tabSelections`,
  `tabAnchors`: a snapshot), and `active()` the record of the current row (`TabHost.current`); numbers
  only, the log not taken. `log.recordsAt(intervals)` (`script_logs`) makes any intervals a set of the log, a
  balanced union of ranges (a selection cut is told by `hasMore` of the array alone, no caveat follows the set).
  `script_attachments`: `log.attachments()` (an array of plain objects, `AttachedFile`, the fields known only) and
  `log.openAttachment(id)` (a log of the investigation) through `AttachmentHost` (`ScriptHost.attachments`), as `script_tabs`
  through `TabHost`: `log_script` knows no catalog of a document and no MCP. The log is asked about at once (`LogSources.outline`, a log
  not open stops the program there) but not leased: a description takes only its columns and
  clock (`LogOutline`, a node of a log not read is of no generation), the snapshot is taken by the
  first value (`LogSources.of`); `log.waitLoaded` / `waitRecords`
  (`ScriptHost.waitLog`), and `log.loading` (`ScriptHost.loading`). Every wait of a program, these and
  `set.waitFirst` (`script_wait`, which then looks at the records written since only, from the last one it saw, which may have got more text; that text
  alone doesn't end the wait of the host, so while that record is unfinished it is looked at again every `lookAgain`), first lets the logs
  go and drops what was computed of their sets (`script_api.letLogsGo`): the program sees them anew after
  it, the values it has stay (a `snapshot()` that is a slice of a bigger set's numbers
  (`RecordNumbers.isPart`) is a copy of its own, so that set is let go); its records are `log.records()` (or `records(from, to)`,
  one check with `set.records` in `script_sets.numbered`), its properties its methods (`id`,
  `count` as `records().count()`, `growing`, `firstRecordNumber`, `columns` (with the `values` of a level
  or an enumeration) and `timeKind`, named by `log_core/log_format.columnKindName`, `log_core/log_message.timeKindName`),
  and a method of a set called on it a wrong argument that says `records()` (`setOnlyMethods`, held to
  the class of a set by a test); `set.log()` is the log of a set; a log returned or written as
  JSON is refused. `log.setTimeZone(minutes)` gives the log the zone its times are written in
  (`LogClock.zoned`; only a log whose clock `takesZone`), told to the host
  (`ScriptHost.zoneGiven`, a delegate) before the log reads its times by it (`LogSource.reclock`:
  from then on); `log.timeZone()` reads it (`LogClock.zoneMinutes`). Whatever a program reads a
  time or a clock of (`isTimeComparable`, `firstTimeUtc`, `timeExtentUtc`, `firstBootMs`, `timeRange`) asks the
  log for its clock now (`script_api.clockNow`): a set keeps none.
  `script_sets`: the methods that give a set of the same log, each one call of
  `log_algebra/operations` or `time_operations.range` (`firstWhere` / `lastWhere`, `union` / `intersection` /
  `difference`, `after` / `before`, `records` (none: the set itself), `indexOf` (−1 if not in it), `timeRange` / `timeRangeBootMs`); a record
  of an argument is a record of the set's log or its number, a time a `Time`, milliseconds UTC or
  a `Date`. What the engine checks (sets of two logs, bounds out of order) is checked there only:
  `guarded` names every error by the call of the program (`union`, not the engine's `unite`).
  `script_tables`: the aggregates of a set (`groupBy` / `distinct` by a key of a column, columns
  or a regular expression and its group; `topMessages`, `extract`, `histogram` from the first
  record of the set or an origin) and the methods of a table (`count`, `at`: a row an object of
  JS, a set of a cell a `RecordSet`, a time a `Time`, a duration milliseconds; `sortBy`, `slice`).
  A time of an argument (`momentOf`, `bootNsOf`, `nsOf`), the columns of an argument (`columnsOf`),
  the bound of rows of a table made of every record (`withinTableRows`: `select`, `extract`)
  and a table of rows made anew (`tableOfRows`, its array of rows counted) are in `script_kinds`.
  A field read rebinds a table of sets like a set (`operations.rebound`, through
  `log_algebra/table.withSets`; `eachSet` walks the sets of the cells for `logsOf`).
  `script_changes`: `set.changes({per, top})` (the global `changes(set, …)`, its form until 2026-12-22, is a
  refusal that names the method; `per` is `log.appColumn()` by default, the column a format marks
  `ColumnInfo.isApp`, and null for the whole set as one app), one call of `log_algebra/changes` (what
  started, stopped, changed of the messages, restarted of the apps; silent and paused, which the engine works out
  too, are left out of the answer: they drew agents off the problem, `docs/experiments/2026-12-24-after-reviews.md`)
  (the values of `per` under `row.values`; `nearby` of the strongest rows, the texts of the records beside the change): three passes, the
  groups by template, program and level and by program and process (`LogSource.group`), the times
  (`timesOf`), judged by pure rules), its rows plain objects of JS; it was JS of `script_library` until
  2026-12-19, which keeps the forms of JS (`familiarForms`) alone: a table and a record set as arrays
  (for...of, spread, `map`, `filter`, `find`, `findIndex`, `some`, `every`, `reduce`, `forEach`, `flatMap`,
  `length`, `toArray()`, a new array each time; a table's `rows` built once and kept on it, a change of that
  array its own), a record's values kept once read (`r.values`) and its row
  (`r.row`), a row of one record an error for the old name of its number (`record`), a time with the methods of a string over its text, and a property a set, a record or a table
  lacks an error saying what it has, the nearest names it has, the value that has the name and the column of a
  record of that id (a `Proxy` under their prototypes; `then` stays undefined); `at(-1)` and
  `slice(from, to)` counted from the end below 0 are the engine's own (`script_api`), as an array's. Where an
  argument may be of either shape, the engine takes both: a column as its id or `col(id)` (`columnIdsOf`),
  `text()` a regular expression or a string as it is (`Check.Contains` in the text of the record), a regular
  expression `re()` or a literal of JS `/…/` (its `source` and `flags` read as re's, by the portable dialect:
  `regexOfValue`), a predicate one too or a regular expression as the predicate of the text (`predicateOfValue`);
  `set.first` / `set.last` the numbers of its ends, as `JSON.stringify` of a set (`{count, first, last}`) and a row have them
  (a call of one by its old name, `first(p)`, gets a hint: the old names are data of `script_sets`, `renamedSetMethods`,
  which `script_run` applies to the call at the place of a TypeError, never by the text of the error), a
  number not finite an answer of null; options are plain objects (`optionsOf`). Other names of levels and
  labels are of the filters (filters.md).
  `script_times`: time across logs, each one call of `log_algebra/time_operations`: windows of time
  (`around`, the global `timeWindow`; the class `TimeWindows` of `script_kinds`, its methods `count`, `at` and
  `slice` here, a part made anew by `TimeWindows.of` with every log of the windows; their times counted in `valueBytes`), `within`, the neighbourhoods (`precededBy`, `followedBy`,
  `notPrecededBy`, `notFollowedBy`; `{undecided: true}` is `Verdict.undecided`), `clockOffsets`
  (a table). Windows are answered (`mcp/tools/script_answer`: each kind of value by `mcp/tools/script_answer_kinds`, an array or an object by `mcp/tools/script_answer_structure`; its rows by `AnswerRows` like those of a
  set and a table) and kept in a field of an investigation like every value. An option true or false of a
  call is read by `script_api.flagOf`.
  `script_spans`: spans, each one call of `log_algebra/span_operations` (`blocks` with
  `{key, group, column, maxSpanMs}`, `gapRuns`; the class `SpanSet` of `script_kinds`, `JsSpans`,
  its spans counted in `valueBytes`: `count`, `at` (a span a plain object of JS: from, to (its records [from, to)),
  startTime a `Time` or milliseconds since boot, durationMs, status, depth; `Span` of D is `{from, to}` too), `slice`, `unclosed`,
  `orphans`, `overLimit`, `atDepth`, `starts` / `ends`, `durations` (refused above `tableRows`),
  `overlapping` / `containing` / `during`, `windows`), and `withinSpans`, the branch of `within`
  `script_times` takes for spans (refused for spans of another log, with the hint to `windows()`).
  The key of `groupBy`, `blocks` and `gapRuns` is one parse, `script_kinds.keyOf` (its regular
  expression, group and column `regexKeyOf`, `extract`'s too; a grouping of a key
  `Grouping.byKey` (`log_algebra/grouping`)); the options of every call are checked by
  `script_api.optionsOf`. A set of spans of a program is of one log (`SpanSet.onlyLog`, an internal
  fault else); its answer (`mcp/tools/script_answer.valueAnswer`) reads the clock of that log from the
  evaluation of the run (`ClockOf`: the answer is written before it is closed); it is kept in a field like a set and read again (`operations.rebound`).
