# Working file of the description of run_script (temporary)

A snapshot of assist11, no longer kept: since 2026-12-20 (branch `top-messages-pages`, the description restructured) `source/mcp/texts/run_script.md` is edited itself and this file is not in step with it. It was built from it: the texts of the entries one after another, in the order of this file; the headings `##`/`###` and the note lines `> ` left out.
Source: mcp-assist, build assist11. The client cuts the description at character 16378. Calls: over 136 runs (3439 programs) of all the series of `build/mcp-eval`, by a plain match of the name: for words common in JS (`first`, `values`, `slice`, `filter`) the numbers are too high.

## Overview: what a program is, first examples, recipes

### What a program is
> at 0, 411 chars, seen; calls (programs/runs): —
> was: Run a short JavaScript program over logs and get one answer. The program is the body of a function: it ends with `return` of what you need: a record set, a record, a time, a table, windows of time, spans, a number, a string, true, false, null, or arrays and objects of these nested as you like (a record or a set inside is shown and kept as itself). Write one program per question, branch inside it and return everything you need at once ({total: s.count(), first: s.at(0), top: s.topMessages(5)}); return when your judgement is needed. Calls are synchronous, no await; no network or console, and no files but the logs it opens.
Run a short JavaScript program over logs and get one answer. The program is the body of a function ending with `return` of what you need: sets, records, times, tables, plain values, or arrays and objects of these. One program a question: branch inside it and return everything at once ({total: s.count(), first: s.at(0), top: s.topMessages(5)}). Synchronous, no await; no network, console or files but its logs.

### Notation
> at 412, 144 chars, seen; calls (programs/runs): —
> was: The functions are given as declarations of TypeScript, to read their types: a program is plain JavaScript. Every function checks its arguments: a wrong type or value throws BadArgument with a hint.
Functions are given as TypeScript declarations, for their types: a program is plain JavaScript. A wrong argument throws BadArgument with a hint.

### Conventions
> at 557, 482 chars, seen; calls (programs/runs): —
Conventions: a range [from, to) excludes to; a position below 0 counts from the end; a time is milliseconds since 1970 UTC, a duration milliseconds; null: there is none; options come last, as an object.
interface Seq<T> {  // RecordSet, Table, Spans, Windows
  count(): number
  at(k: number): T | null  // one element, at(-1) the last; walk a set or a table by for…of or map, not at(i) in a loop
  slice(from: number, to?: number): this  // as Array.slice: slice(-10) the last 10
}

### Examples of programs
> at 1040, 324 chars, seen; calls (programs/runs): —
> was: Examples:
> was:   return investigation.log = openLog("/logs/a.dlt");
> was:   return investigation.log.records().where(col("level").eq("error").and(text(re("timeout", "i"))));
> was:   const net = investigation.log.records().where(col("tag").eq("Net"));
> was:   return net.where(text(re("retry"))).count();
> was:   const crash = investigation.log.records().first(text(re("FATAL"))).at(0);
> was:   return investigation.log.records().before(crash).last(col("level").eq("error"), 5);
Examples:
  return investigation.log = openLog("/logs/a.dlt");
  return investigation.log.records().where(col("level").eq("error").and(text(re("timeout", "i"))));
  const crash = investigation.log.records().first(text(re("FATAL"))).at(0);
  return investigation.log.records().before(crash).last(col("level").eq("error"), 5);

### Recipes
> at 1365, 769 chars, seen; calls (programs/runs): —
> was: Recipes (`app` is the column of the program: app, tag, process or program, as log.columns() tells):
> was:   what changes over a log, the first program to run on a log you look into a fault in:
> was:     return changes(investigation.log.records(), {per: "app"});
> was:   the rare messages: for (const m of set.topMessages(50, {least: true})) m.template, m.count, m.first (a record number), m.records (a set)
> was:   how a message goes over time (a steady rate is background, a change is news):
> was:     return investigation.log.records().where(text(re("timed out"))).histogram(60000);
> was:   the requests with no answer: requests.notFollowedBy(answers, 5000), keyed as blocks() takes it
Question → tool. Errors at a steady rate are background: a fault is what changed, stopped or never came; return when your judgement is needed. (`app`: the column of the program, as log.columns() tells: app, tag, process or program)
  what started, stopped, changed, went silent, the first program for a fault: changes(investigation.log.records(), {per: "app"})
  X with no Y after it (a request unanswered, a start not done): x.notFollowedBy(y, 5000); Y with no X before: y.notPrecededBy(x, 5000)
  gaps in a periodic message: set.gapRuns(gapMs); an open with no close: set.blocks(open, close).unclosed()
  the rare messages: set.topMessages(50, {least: true}); a message over time: set.histogram(60000)
  what else happened around X: other.within(x.around(2000, 2000))

## Global functions

### `openLog("/path/a.dlt")`
> at 2135, 195 chars, seen; calls (programs/runs): openLog 186/136
> was: openLog("/path/a.dlt")      opens a log file of this machine, its format detected, ~/ for the home folder; openLog(path, "text") in the format of that id (a format list_tabs or the answer of a log names). A file already open in Log Tracy (as a log of any investigation, or a tab) in the format asked is not read again. A program opens 8 at most; the answer names them with their ids.
declare function openLog(path: string, format?: string): Log  // a log file of this machine (~/ home), its format detected or given by id; not read again if open in Log Tracy; 8 a program at most

### `changes(set, {per, slices, top})`
> at 2331, 545 chars, seen; calls (programs/runs): changes 135/62
> was: changes(set, {per, slices, top}) cuts the set into 8 parts of as many records and gives the messages (templates, apart for each value of `per`) that started (none in the first two parts), stopped (none in the last two), changed (counts by part far from even; the messages of a program in the same parts are one row, `alike` the others), with their counts by part and first and last records; and the values of `per` silent long before the end, paused (quiet far longer than their usual gap, then on again), restarted (a new pid). A message steady over the whole log is in none of them: a lead to look into, not a verdict
declare function changes(set: RecordSet, o?: {per?: string | string[], slices?: number, top?: number}): {records: number, started: Row[], stopped: Row[], changed: Row[], silent: Row[], paused: Row[], restarted: Row[]}
  // cuts the set into `slices` (8) equal parts: the messages (apart for each value of per) that started, stopped or changed their count over the parts (`alike`: others of a program alike), `top` (10) each; the values of per silent before the end, paused, restarted (a new pid). A steady message is in none: leads, not verdicts

### `openLogById(7)`
> at 2877, 151 chars, seen; calls (programs/runs): openLogById 91/4
> was: openLogById(7)             the log of that id: a tab of the user (its id in list_tabs, not the place of the tab), or a log of an investigation (log.id()); it becomes this investigation's too
declare function openLogById(id: number): Log  // the log of a tab (its id in list_tabs) or of an investigation (log.id()); it joins this investigation

### `tab(7)`
> at 3029, 450 chars, seen; calls (programs/runs): tab 0/0
> was: tab(7)                     a tab of the user while shared: tab(7).filter() the predicate of its filter, as the tab shows records (openLogById(7).records().where(tab(7).filter())); tab(7).selectedIndexes(), tab(7).anchorIndexes() the records the user selected, anchored, as an array of intervals {first, end} (record numbers, end excluded), the first ones only of very many: s.hasMore if there are more, s.count the records in all; read once a program, as they were then; their records are openLogById(7).recordsAt(s); tab(7).activeIndex() the record of the row the user picked last, or null. Numbers only: the log is not taken
declare function tab(id: number): Tab  // a tab of the user while shared (numbers only)
interface Tab {
  filter(): Predicate  // the filter it shows records by
  selectedIndexes(): Intervals  // the records selected
  anchorIndexes(): Intervals  // the records anchored
  activeIndex(): number | null  // the record picked last
}
type Intervals = {first: number, end: number}[]  // end excluded; .hasMore, .count: all; log.recordsAt(s) their records

### `col("id")`
> at 3480, 372 chars, seen; calls (programs/runs): col 1249/134
> was: col("id")                  a column (log.columns() tells the ids), with
> was:     .eq(v, {ignoreCase}), .ne(v, {ignoreCase}), .in([v, w], {ignoreCase}), .contains(v, {ignoreCase}), .range(min, max), .matches(re(...))
declare function col(id: string): Column  // a column; log.columns() tells the ids
interface Column {  // c: {ignoreCase?: boolean}
  eq(v: string | number, c?): Predicate
  ne(v: string | number, c?): Predicate
  in(vs: (string | number)[], c?): Predicate
  contains(v: string, c?): Predicate
  range(min: number, max: number): Predicate
  matches(re: Regex): Predicate
}

### `text(re(...))`
> at 3853, 94 chars, seen; calls (programs/runs): text 1184/129, re 1192/130
> was: text(re(...))              a regular expression in the text of the record
declare function text(re: Regex): Predicate  // a regular expression in the text of the record

### `re("pattern", "flags")`
> at 3948, 102 chars, seen; calls (programs/runs): re 1192/130
> was: re("pattern", "flags")     a regular expression of the portable dialect; flags i, s, m
declare function re(pattern: string, flags?: string): Regex  // of the portable dialect; flags i, s, m

### `p.and(q), p.or(q), p.not()`
> at 4051, 99 chars, seen; calls (programs/runs): and 109/44, or 175/69, not 50/31
> was: p.and(q), p.or(q), p.not() predicates joined
interface Predicate { and(q: Predicate): Predicate; or(q: Predicate): Predicate; not(): Predicate }

### `timeWindow(from, to)`
> at 4151, 101 chars, seen; calls (programs/runs): timeWindow 0/0
> was: timeWindow(from, to)       one window of time, [from, to): to excluded; a time as in timeRange
declare function timeWindow(from: TimeLike, to: TimeLike): Windows  // one window of time, [from, to)

### `isTimeComparable(a, b)`
> at 4253, 217 chars, seen; calls (programs/runs): isTimeComparable 0/0
> was: isTimeComparable(a, b)     whether times of two logs (numbers, logs or sets of them) can be compared: of one log always; of two, only if both are UTC: written in UTC or given a zone (else their clocks may differ by hours: ask the user the zone of each)
declare function isTimeComparable(a: Log | RecordSet | number, b: Log | RecordSet | number): boolean  // of one log yes; of two only if both are UTC (written in UTC or given a zone): else ask the user the zone of each

## A log

### `a log`
> at 4471, 511 chars, seen; calls (programs/runs): —
> was: a log                      not a set; its records are log.records(), all of them (log.records(from, to): those numbered [from, to), to excluded; log.recordsAt([{first, end}, ...]): those of the intervals). Its properties: id(), count() (how many records it has), growing() (more may come: a stream, a file written on or not read whole), firstRecordNumber() (of a stream, those before it are gone), columns() (each with its id, title, kind, time, values of a level or an enumeration), timeKind() (absolute, local, localnoyear, sinceboot, none), timeZone(), setTimeZone(minutes)
interface Log {  // not a set
  records(from?: number, to?: number): RecordSet  // all, or numbered [from, to)
  recordsAt(intervals: {first: number, end: number}[]): RecordSet
  id(): number
  count(): number
  growing(): boolean  // more may come: a stream, a file written on
  firstRecordNumber(): number  // of a stream: those before are gone
  columns(): {id: string, title: string, kind: string, time?: string, values?: string[]}[]
  timeKind(): "absolute" | "local" | "localnoyear" | "sinceboot" | "none"

### `log.waitLoaded({timeout})`
> at 4983, 268 chars, seen; calls (programs/runs): waitLoaded 194/133
> was: log.waitLoaded({timeout})  waits until a log is loaded; log.waitRecords(n, {timeout}) until it has records up to #n-1 (a stream, a log loading). timeout in milliseconds, 60000 at most and by default. true: it did; false: the time ran out, or the log won't grow any more. log.loading(): true while it loads (a stream: while what it had at first is read; false for a log lost or failed while loading, which loads no further; growing() tells whether more may come). count(), growing() and firstRecordNumber() read the log, as every value of it does: a log still loading is read as far as it is loaded
  loading(): boolean
  waitLoaded(o?: {timeout?: number}): boolean  // waits until it is loaded (ms, 60000 at most and by default); false: the time ran out, or it won't grow
  waitRecords(n: number, o?: {timeout?: number}): boolean  // waits for the records up to #n-1

### `log.setTimeZone(minutes)`
> at 5252, 226 chars, seen; calls (programs/runs): setTimeZone 0/0
> was: log.setTimeZone(minutes)   gives the log (all of it; of a set found: set.log().setTimeZone) the zone its times are written in, minutes east of UTC (120: UTC+2; -300: UTC-5), or null: as the log says. From then on, in this program and the next ones of its investigation, its times are UTC by it (firstTimeUtc, tables, isTimeComparable); times and tables found before stay as they were, sets hold. The zone is of the file for the investigation, saved with its fields (a program whose fields are not saved keeps none); other investigations and the app don't see it. A log written in UTC may take one too (a device that wrote its local time); one without a year or of a time since boot may not. The rows of records in answers still write the time as the log does. Ask the user the zone, don't guess it
  setTimeZone(minutes: number | null): void  // the zone its times are written in, minutes east of UTC (120: UTC+2; null: as the log says); from then on, in the investigation, its times are UTC by it. Ask the user, don't guess

### `log.timeZone()`
> at 5479, 106 chars, seen; calls (programs/runs): timeZone 3/1
> was: log.timeZone()             the zone of the log in minutes east of UTC: 0 for a log written in UTC; null if none is given to a log of a local time, or it can't take one
  timeZone(): number | null  // minutes east of UTC; 0: written in UTC; null: a local time with none given

### `log.attachments()`
> at 5586, 88 chars, seen; calls (programs/runs): attachments 6/6
> was: log.attachments()          the files sent inside a log (DLT; [] for other formats): an array of {id, name, date, size, packets, received, inTurn, state (complete, incomplete: packets missing, sending: the log still loads, failed: the sender reported error and osError), record and lastRecord (the records that carried it: log.recordsAt([{first: a.record, end: a.lastRecord + 1}])), serial, kind ("LZ4 archive"), logFormat (the format that reads it as a log)}, a field left out when not known. Its first bytes are read for its kind
  attachments(): Attachment[]  // the files sent inside a DLT log ([] for other formats)

### `log.openAttachment(id)`
> at 5675, 320 chars, seen; calls (programs/runs): openAttachment 0/0
> was: log.openAttachment(id)     the file of that id as a log of the investigation, its format detected (or openAttachment(id, "dlt")): a log with all its methods, counted in the 8 a program opens; another format is another log; an archive (one file compressed by gzip is none) or a file still sending is refused, an incomplete one is its bytes up to its first missing packet
  openAttachment(id: number, format?: string): Log  // that file as a log (one of the 8); not an archive or a file still sending
}
interface Attachment { id: number, name: string, size: number, state: "complete" | "incomplete" | "sending" | "failed", record: number, lastRecord: number, kind: string, logFormat: string }

## A record set: how it works

### A set is a description (laziness)
> at 5996, 221 chars, seen; calls (programs/runs): —
> was: A set is a description: no record is read until a value is asked of it (count(), at(), rank(), a time, a table, the return), and then the whole chain is done at once: where(p).count() builds no list, where(p).slice(0, 5) stops at the fifth record, a set used in two places is read once. Of a set you have (a field of the investigation, row.records of a group) and a predicate, write known.where(p): the records of known alone are read, not the log
A record set is a description: nothing is read until a value is asked, then the whole chain at once: where(p).count() builds no list, slice(0, 5) stops at the fifth record. known.where(p) reads the records of known alone.

### A record set as an array
> at 6218, 139 chars, seen; calls (programs/runs): —
> was: A record set has no index: count() it (length too), narrow it with where(), page it with slice(from, to) as an array's (slice(-10): the last 10); a small one is walked as an array: for (const r of set.slice(0, 50)) r.record, r.values.payload (the values by the ids of the columns; a time reads as its ISO text, t.slice(11, 19), and counts as milliseconds, t2 - t1).
A record set is walked as an array: for (const r of set.slice(0, 50)), set.toArray(), map, filter, length; a big one by parts with slice().

### `Record`
> at 6358, 185 chars, seen; calls (programs/runs): —
> was: interface Record {  // set.at(k), for (const r of set.slice(0, 50)), set.toArray()
> was:   record: number  // its number in the log
> was:   values: {[column: string]: any}  // its values by the ids of the columns: r.values.payload; a time is a Time
> was:   row: {record: number, values: object}
> was: }
interface Record {
  record: number  // its number in the log
  values: {[column: string]: any}  // by the ids of the columns: r.values.payload
  row: {record: number, values: object}
}

## A record set: narrowing and positions

### `set.where(predicate)`
> at 6544, 134 chars, seen; calls (programs/runs): where 2052/136
> was: set.where(predicate)       the records of a set a predicate matches
interface RecordSet extends Seq<Record> {  // an array too: for (const r of set), map, filter, length
  where(p: Predicate): RecordSet

### `set.first(p, n), set.last(p, n)`
> at 6679, 271 chars, seen; calls (programs/runs): first 623/126, last 295/107
> was: set.first(p, n), set.last(p, n) the first / last n (1 if left out) records of a set p matches; the scan stops at them; set.first(), set.last(5) of all the set
  first(n?: number): RecordSet  // the first n (1)
  first(p: Predicate, n?: number): RecordSet  // the first n that p matches; the scan stops there
  last(n?: number): RecordSet  // the last n (1)
  last(p: Predicate, n?: number): RecordSet  // the last n that p matches

### `set.after(r), set.before(r)`
> at 6951, 177 chars, seen; calls (programs/runs): after 48/27, before 37/16
> was: set.after(r), set.before(r) the records of a set after / before the record r (not it): a record (set.at(k)) or its number in the log
  after(r: Record | number): RecordSet  // the records after r (a record or its number in the log), not r
  before(r: Record | number): RecordSet  // the records before r, not r

### `set.records(from, to)`
> at 7129, 87 chars, seen; calls (programs/runs): records 3412/136
> was: set.records(from, to)      the records of a set numbered [from, to), to excluded: set.records(n, n + 1) the record n
  records(from: number, to: number): RecordSet  // those numbered [from, to) in the log

### `set.rank(r)`
> at 7217, 74 chars, seen; calls (programs/runs): rank 4/4
> was: set.rank(r)                the position of the record r in a set, or null if it is not in it
  rank(r: Record | number): number | null  // the position of r in the set

### `a.union(b), a.intersection(b), a.difference(b)`
> at 7292, 177 chars, seen; calls (programs/runs): union 16/8, intersection 6/2, difference 10/6
> was: a.union(b), a.intersection(b), a.difference(b) the records of a or b, of both, of a and not b: sets of one log (relate logs by time)
  union(b: RecordSet): RecordSet  // of one log (relate two logs by time)
  intersection(b: RecordSet): RecordSet
  difference(b: RecordSet): RecordSet  // in this set, not in b

### `set.snapshot()`
> at 7470, 55 chars, seen; calls (programs/runs): snapshot 0/0
> was: set.snapshot()             the records of a set read now, as a set of its own, a list of those records: it grows no more; a set built of very many steps (a loop that grows it) has to be fixed on the way
  snapshot(): RecordSet  // the records read now, fixed

### `set.log()`
> at 7526, 34 chars, seen; calls (programs/runs): log 1942/108
> was: set.log()                  the log of a set
  toArray(): Record[]
  log(): Log

### `set.waitFirst({timeout})`
> at 7561, 220 chars, seen; calls (programs/runs): waitFirst 1/1
> was: set.waitFirst({timeout})   the first record of a set; while it has none, waits for one to be written (a stream, a log being written), looking at what is new alone; null if the time ran out or none can come. A set with records already answers at once: wait for those after a record seen, errors.after(seen).waitFirst(). Not of a set cut by first, last or slice, nor of one found already (snapshot(), a field kept of a snapshot, a group, timeRange, within, precededBy and the like, spans.starts() and ends(), timeRangeBootMs of a log whose time is since boot) or before a record
  waitFirst(o?: {timeout?: number}): Record | null  // the first record, waiting for one to be written (a stream); null: the time ran out. errors.after(seen).waitFirst(): the next one. Not of a set found already or cut
}

## A record set: summaries and tables

### `set.topMessages(n, {per, least})`
> at 7782, 517 chars, seen; calls (programs/runs): topMessages 1257/133
> was: set.topMessages(n, {per, least}) the n most frequent messages, numbers, hex and base64 left out (template "retry # of #"): template, count, records, filled (the template with the values put back: one value of a # in all its records the value, up to 8 "{0|5}", more "#"; a value past 40 units cut, with "…" after it; {, |, }, # of a value not escaped), varying (the # of more than 8 values, numbered from 1 among the # of values, a # written in the text not counted: "#2: >8 values, 3..42000", the least and the most of numbers; then notes: places past #64 not summed up, records of another count of places left out; joined by "; ", "" if none; a run of base64 is one value, even of several words); {least: true}: the least frequent (a rare message is often the one); {per: "app"} or {per: ["ecu", "app"]}: a message counted apart for each app, a column of the row each; n rows in all, not n for each app
interface RecordSet {
  topMessages(n: number, o?: {per?: string | string[], least?: boolean}): Table<{template: string, count: number, records: RecordSet, filled: string, varying: string}>
    // the n most frequent messages, numbers, hex and base64 as # ("retry # of #"); least: the rarest (a rare message is often the one); per: "app" or ["ecu", "app"]: counted apart for each value, n rows in all
    // filled: the template with its values: one as it is, up to 8 {0|5}, more #; varying: "#2: >8 values, 3..42000"

### `set.histogram(stepMs, {origin})`
> at 8300, 197 chars, seen; calls (programs/runs): histogram 276/74
> was: set.histogram(stepMs, {origin}) how many records a step of time, the steps with records: time, count; from the first record of the set; {origin: 0}: from midnight UTC (of a log of a time since boot: from boot), or from a time. The time of a step UTC, of a log of a time since boot milliseconds since boot
  histogram(stepMs: number, o?: {origin?: TimeLike}): Table<{time: Time | number, count: number}>  // records a step, the steps with records; from the first record, or from origin (0: midnight UTC)

### `set.groupBy(key)`
> at 8498, 301 chars, seen; calls (programs/runs): groupBy 443/74
> was: set.groupBy(key)           a table: a row a value of the key, in the order of their first records: its fields (col.<id> of a column, value of a regular expression), count, records (the records of the group); the records without the key a last row of none. A key: a column "app", columns ["ecu", "app"], or a regular expression and its group, a number or a name: groupBy(re("user=(\\w+)"), 1), {column: "payload"} to look in a column, not the text of the record
  groupBy(key: string | string[]): Table<Row>  // a row a value of the columns ("app", ["ecu", "app"]): its fields col.<id>, count, records; no key: a last row
  groupBy(re: Regex, group: number | string, o?: {column?: string}): Table<Row>  // a row a value of the group: groupBy(re("user=(\\w+)"), 1)

### `set.distinct(key)`
> at 8800, 139 chars, seen; calls (programs/runs): distinct 18/8
> was: set.distinct(key)          the same without records
  distinct(key: string | string[] | Regex, group?: number | string, o?: {column?: string}): Table<Row>  // as groupBy, rows without records

### `set.materialize(["id", …])`
> at 8940, 163 chars, seen; calls (programs/runs): materialize 96/19
> was: set.materialize(["id", …]) a table of the record and the values of these columns of each record (none named: all), a set of {{tableRows}} records at most: slice() a bigger one
  materialize(columns?: string[]): Table<Row>  // a row a record: record and the values of these columns (all if none); {{tableRows}} records at most: slice() more

### `set.extract(re, group, {column})`
> at 9104, 173 chars, seen; calls (programs/runs): extract 97/23
> was: set.extract(re, group, {column}) a row a record the group is found in: record, value; a set of {{tableRows}} records at most: slice() a bigger one
  extract(re: Regex, group: number | string, o?: {column?: string}): Table<{record: number, value: string}>  // a row a record the group is found in; {{tableRows}} at most
}

### `table.count(), table.at(k)`
> at 9278, 212 chars, seen; calls (programs/runs): count 2367/136, at 1176/124
> was: table.count(), table.at(k) how many rows; the row k as an object of its fields, or null: row["col.app"], row.count, row.records (a record set like any other: count(), at(0), not a number), row.first and row.last (the numbers of the first and the last record of its set), a time an object of time, a time since boot milliseconds, no value null. A table is walked as an array of such rows: for (const row of t), t.map(...), t.filter(...), t.rows, t.length; a field is read once, as the program first asks for it
interface Table<Row> extends Seq<Row> {  // an array too: for (const row of t), t.map, t.filter, t.length; row["col.app"], row.count, row.records (a record set, not a number), row.first, row.last (record numbers)

### `table.sortBy(field, {descending})`
> at 9491, 141 chars, seen; calls (programs/runs): sortBy 21/5
> was: table.sortBy(field, {descending}) the rows by a field, stable, no value last: sortBy("count", {descending: true}).slice(0, 10) the top 10
  sortBy(field: string, o?: {descending?: boolean}): Table<Row>  // stable, no value last: sortBy("count", {descending: true}).slice(0, 10)
}

## Time

### A time
> at 9633, 273 chars, seen; calls (programs/runs): —
> was: A time is an object shown as a time; in arithmetic it is milliseconds since 1970 with a fraction: t2 - t1 is the milliseconds between, +t the number (t1 === t2 compares the objects: compare +t1 === +t2); JSON.stringify writes it as the answer does, UTC text
interface Time {}  // shown as ISO text of UTC, with the methods of a string (t.slice(11, 19)); in arithmetic milliseconds since 1970: t2 - t1, +t; compare +t1 === +t2
type TimeLike = Time | number | Date  // ms since 1970 UTC; a Date of a string needs its zone (Z, +02:00)

### `set.firstTimeUtc(), set.lastTimeUtc()`
> at 9907, 161 chars, seen; calls (programs/runs): firstTimeUtc 53/28, lastTimeUtc 47/27
> was: set.firstTimeUtc(), set.lastTimeUtc()   the time of the first / last record of a set with one, as UTC as its log can tell it, or null (a log whose time is since boot alone has none)
interface RecordSet {
  firstTimeUtc(): Time | null  // of the first record with a time; null for a log with a time since boot alone
  lastTimeUtc(): Time | null

### `set.timeExtentUtc()`
> at 10069, 206 chars, seen; calls (programs/runs): timeExtentUtc 40/19
> was: set.timeExtentUtc()         the least and the most time of the records of a set (not of the first and the last: a log glued from several or of several ECUs goes back in time), exact over every record of the set the log had: {min, max, from, to}. min, max: times as above. from, to: the first and the last record of the LOG read (not of the set): to below the last record of the log now means it grew since (log.waitLoaded() first for a whole log); from above 0 means the records before it were gone (a stream keeps its latest ones). Null: the whole answer for a log whose time is since boot alone; min and max when no record of the set has a time; from and to when the log had no record
  timeExtentUtc(): {min: Time, max: Time, from: number, to: number} | null  // min, max: the least and the most time of all the records (a glued log goes back in time); from, to: the records of the log read

### `set.firstBootTimeMs(), set.lastBootTimeMs()`
> at 10276, 202 chars, seen; calls (programs/runs): firstBootTimeMs 20/13, lastBootTimeMs 17/11
> was: set.firstBootTimeMs(), set.lastBootTimeMs() the time since boot of the device, in milliseconds, of a log whose time is since boot (dmesg) or that has one (the timestamp of DLT); else null. In DLT each ECU counts from its own start, again after a restart: narrow to one first, where(col("ecu").eq("ECU1"))
  firstBootTimeMs(): number | null  // ms since boot, of a log that has it (dmesg, the timestamp of DLT); each ECU of DLT counts from its own start: narrow to one first
  lastBootTimeMs(): number | null

### `set.timeRange(from, to)`
> at 10479, 124 chars, seen; calls (programs/runs): timeRange 58/26
> was: set.timeRange(from, to)    the records of a set with a time from to to, UTC, [from, to): to excluded (a record on the bound of two ranges in a row is in the second; the records of the time t: timeRange(t, +t + 0.001)); a time is one of a set (firstTimeUtc()), milliseconds since 1970 UTC or a Date, each bound as you like: timeRange(new Date("2025-11-03T14:22:00Z"), t + 5000). Write the zone of a Date of a string (Z or +02:00): one without is read in the zone of the machine
  timeRange(from: TimeLike, to: TimeLike): RecordSet  // the records with a time in [from, to), UTC: timeRange(t, +t + 5000)

### `set.timeRangeBootMs(from, to)`
> at 10604, 91 chars, seen; calls (programs/runs): timeRangeBootMs 0/0
> was: set.timeRangeBootMs(from, to) the same in milliseconds since boot, [from, to), of a log whose time is since boot (dmesg) or that has one (the timestamp of DLT)
  timeRangeBootMs(from: number, to: number): RecordSet  // as timeRange, in ms since boot
}

### The zone times are written in
> at 10696, 135 chars, seen; calls (programs/runs): —
> was: The times of records are written in the zone of the user with its offset (a local time of a log, of no zone, without one); a time of a program and the times of a table in UTC, its durations in milliseconds.
Answers write the times of records in the zone of the user with its offset; the times of a program and of tables are UTC, durations ms.

### Times of two logs
> at 10832, 80 chars, seen; calls (programs/runs): —
> was: Times of two logs are related as isTimeComparable says; if they can't be, the answer says so.
Times of two logs relate only as isTimeComparable says; else the answer says so.

## Relations in time: one event after another, windows, two logs

### `x.precededBy(y, dtMs), x.followedBy(y, dtMs)`
> at 10913, 604 chars, seen; calls (programs/runs): precededBy 0/0, followedBy 0/0, notPrecededBy 0/0, notFollowedBy 3/1
> was: x.precededBy(y, dtMs), x.followedBy(y, dtMs) the records of x with a record of y (a set of any log) at most dtMs before / after them; x.notPrecededBy(y, dtMs), x.notFollowedBy(y, dtMs) those with none: requests.notFollowedBy(answers, 2000) the requests with no answer in 2 s. Of a log still written, a record too recent to tell is left out and the answer says so; {undecided: true} gives those records
interface RecordSet {  // y and windows of any log, by time
  precededBy(y: RecordSet, dtMs: number): RecordSet  // the records with one of y at most dtMs before
  followedBy(y: RecordSet, dtMs: number): RecordSet  // the records with one of y at most dtMs after
  notPrecededBy(y: RecordSet, dtMs: number): RecordSet  // the records with none of y dtMs before
  notFollowedBy(y: RecordSet, dtMs: number): RecordSet  // the records with none of y dtMs after: requests.notFollowedBy(answers, 2000)
    // of a log still written, records too recent to tell are left out ({undecided: true} third gives them)

### `set.around(beforeMs, afterMs)`
> at 11518, 128 chars, seen; calls (programs/runs): around 3/3
> was: set.around(beforeMs, afterMs) windows of time from beforeMs before to afterMs after each record of the set with a time, [t - beforeMs, t + afterMs): a record afterMs after not in, around(5000, 0) not the time t itself; those that overlap or touch joined
  around(beforeMs: number, afterMs: number): Windows  // [t - beforeMs, t + afterMs) around each record, overlapping ones joined

### `set.within(windows)`
> at 11647, 127 chars, seen; calls (programs/runs): within 3/3
> was: set.within(windows)        the records of a set (of any log) with a time in the windows, by the clock of its log: other.records().within(log.records().where(text(re("restart"))).around(5000, 5000)) the records of the other log within 5 s of a restart in log
  within(w: Windows): RecordSet  // the records with a time in the windows: other.records().within(restarts.around(5000, 5000))

### `a.clockOffsets(b)`
> at 11775, 259 chars, seen; calls (programs/runs): clockOffsets 61/38
> was: a.clockOffsets(b)          by an event in two logs (a and b its records in each), how far the clock of b is from that of a: a table of one row, pairs, median, q1, q3, min, max in milliseconds (a median near whole hours is a difference of zones). The nearest records are paired: the event must be rarer than the offset
  clockOffsets(b: RecordSet): Table<{pairs: number, median: number, q1: number, q3: number, min: number, max: number}>  // the records of one event in two logs: how far the clock of b is from this one, ms (whole hours: a zone); the event rarer than the offset

### `windows.count(), windows.at(k)`
> at 12035, 58 chars, seen; calls (programs/runs): count 2367/136, at 1176/124
> was: windows.count(), windows.at(k) how many windows; the window k, {from, to} of times ([from, to): to excluded), or null
}
interface Windows extends Seq<{from: Time, to: Time}> {}

## Spans: blocks and runs

### `set.blocks(open, close, {key, group, column, maxSpanMs})`
> at 12094, 398 chars, seen; calls (programs/runs): blocks 39/31
> was: set.blocks(open, close, {key, group, column, maxSpanMs}) spans: the blocks of the log of a set from a record open matches to one close matches (predicates as where takes), nested ones deeper; key as groupBy takes it pairs records of one value (a regular expression is looked for in both): log.records().blocks(text(re("req id=")), text(re("resp id=")), {key: re("id=(\\d+)"), group: 1, maxSpanMs: 2000}).overLimit() the requests answered after 2 s
interface RecordSet {
  blocks(open: Predicate, close: Predicate, o?: {key?: string | string[] | Regex, group?: number | string, column?: string, maxSpanMs?: number}): Spans
    // from a record open matches to one close matches, nested ones deeper; key pairs the records of one value: blocks(text(re("req id=")), text(re("resp id=")), {key: re("id=(\\d+)"), group: 1, maxSpanMs: 2000}).overLimit()

### `set.gapRuns(gapMs, {key, group, column})`
> at 12493, 186 chars, seen; calls (programs/runs): gapRuns 209/61
> was: set.gapRuns(gapMs, {key, group, column}) spans: the runs of records of a set with at most gapMs between neighbours (with a key, of each value apart)
  gapRuns(gapMs: number, o?: {key?: string | string[] | Regex, group?: number | string, column?: string}): Spans  // runs of records at most gapMs apart (for each value of the key apart)

### `set.within(spans)`
> at 12680, 77 chars, seen; calls (programs/runs): within 3/3
> was: set.within(spans)          the records of a set within spans of its log, by their numbers
  within(s: Spans): RecordSet  // the records inside the spans (of its log)
}

### `spans.count(), spans.at(k), spans.slice(from, to)`
> at 12758, 35 chars, seen; calls (programs/runs): count 2367/136, at 1176/124, slice 1789/136
> was: spans.count(), spans.at(k), spans.slice(from, to) how many; the span k, {first, length, start, duration, status, depth} (its first record and how many it reaches over: [first, first + length), a time or milliseconds since boot, milliseconds, closed / unclosed / orphanClose / overLimit, how deep it is nested), or null; a part of them
interface Spans extends Seq<Span> {

### `spans.unclosed(), spans.orphans(), spans.overLimit()`
> at 12794, 151 chars, seen; calls (programs/runs): unclosed 0/0, orphans 0/0, overLimit 0/0
> was: spans.unclosed(), spans.orphans(), spans.overLimit() the blocks not closed to the end of the log; the closings with no opening; the blocks longer than maxSpanMs
  unclosed(): Spans  // not closed by the end of the log
  orphans(): Spans  // closings with no opening
  overLimit(): Spans  // longer than maxSpanMs

### `spans.atDepth(min, max)`
> at 12946, 82 chars, seen; calls (programs/runs): atDepth 0/0
> was: spans.atDepth(min, max)    the spans nested min to max deep (0: in none)
  atDepth(min: number, max: number): Spans  // nested min to max deep (0: in none)

### `spans.starts(), spans.ends()`
> at 13029, 88 chars, seen; calls (programs/runs): starts 0/0, ends 0/0
> was: spans.starts(), spans.ends() a record set of their first / last records
  starts(): RecordSet  // their first records
  ends(): RecordSet  // their last records

### `spans.durations()`
> at 13118, 140 chars, seen; calls (programs/runs): durations 0/0
> was: spans.durations()          a table of the spans: log, first, length, start, duration, status, depth, the fields of their key; {{tableRows}} spans at most: slice() more. With a key it reads the first record of each span: keep it in a variable, not durations() in a loop
  durations(): Table<Row>  // log, first, length, start, duration, status, depth, the fields of the key; {{tableRows}} at most; call it once

### `s.overlapping(t), s.containing(t), s.during(t)`
> at 13259, 215 chars, seen; calls (programs/runs): overlapping 0/0, containing 0/0, during 0/0
> was: s.overlapping(t), s.containing(t), s.during(t) the spans of s that share a time with a span of t, contain one, lie within one (t of any log)
  overlapping(t: Spans): Spans  // the spans sharing a time with a span of t (of any log)
  containing(t: Spans): Spans  // the spans containing a span of t
  during(t: Spans): Spans  // the spans within a span of t

### `spans.windows()`
> at 13475, 309 chars, seen; calls (programs/runs): windows 0/0
> was: spans.windows()            their windows of time, the last record of each in, those that overlap or touch joined: other.records().within(sessions.windows()) the records of the other log during any of the sessions (during each: walk sessions.at(k) and timeWindow(start, +start + duration + 0.001)). Of a log whose clock goes back, within(spans) and within(spans.windows()) of it differ
  windows(): Windows  // their windows of time, joined: other.records().within(sessions.windows())
}
interface Span { first: number, length: number, start: Time | number, duration: number, status: "closed" | "unclosed" | "orphanClose" | "overLimit", depth: number }  // the records [first, first + length); ms

### Unclosed blocks of a log still written
> at 13785, 87 chars, seen; calls (programs/runs): —
> was: Of a log still written an unclosed block may close and a run go on: the answer says so.
In a log still written an unclosed block may close and a run go on: the answer says so.

## The fields of an investigation

### A program runs in an investigation
> at 13873, 155 chars, seen; calls (programs/runs): —
> was: It runs in an investigation (create_investigation first, one a question): `investigation` in the program is the investigation's object, its fields kept between its programs (see below).
A program runs in an investigation (create_investigation first, one a question): `investigation` is its object, whose fields are kept between its programs.

### A log opened is the investigation's
> at 14029, 131 chars, seen; calls (programs/runs): —
> was: The log is the investigation's from then on, until close_log or close_investigation: keep it in a field (investigation.ecu = openLog(path)) and the later programs read investigation.ecu.
A log opened is the investigation's until close_log or close_investigation: keep it in a field (investigation.ecu = openLog(path)).

### The fields of an investigation
> at 14161, 651 chars, seen; calls (programs/runs): —
> was: The fields of the investigation: investigation.errors = set keeps a value for the later programs of the investigation, read as investigation.errors (`return investigation.errors.slice(20, 40);`, investigation.errors.where(...)); return investigation.errors = set to see it too. The fields are saved as the program ends, all at once, only if it ended well and its answer is no error; else none is. A field assigned before it is read is saved; one read is saved if it changed, in place too (investigation.list.push(x)); delete investigation.x or investigation.x = undefined deletes it; null is a value. Sets of the fields are found as the program ends, within its time. A value no field keeps (a function, a cycle) saves none of them, the answer says why. Two programs of an investigation that read and write the same field at once: the later is told to run again. The fields of an investigation are not another's. A set kept as found goes on with its log: read again it gives its records and those written since, the new ones alone read (cut by first, last or slice, it is found anew). To compare with later, keep a list: `investigation.old = errors.snapshot()` stays the records it had, so `errors.difference(investigation.old)` is what came since. A list, a record, spans and a table with record sets (groupBy, topMessages) are kept by their numbers, a log by its id; every set goes stale when its log is let go or read anew (reading the field then fails: find the records again); spans of a log still written are marked as such when read: find them again. A number, a time and a table of values, a string and windows of time are kept by their value and outlive the log. An array or an object is kept as it was: read again with its sets and records, it fails as a whole once one of them is stale. The fields of all investigations of the server, those of other clients too, have one limit and none is dropped to make room: list_investigations tells them and their weight, delete what you don't need or close_investigation an investigation you are done with. A field written over a log still loading is of what it had then, the answer says so.
investigation.errors = set keeps a value for later programs; the fields are saved as the program ends well, all at once; delete investigation.x deletes. A set kept follows its log: read again, it has new records too (to compare: investigation.old = errors.snapshot(), then errors.difference(investigation.old)). Sets, records, spans and tables of sets go stale when their log is let go or read anew: find them again; plain values, times and windows outlive it. Two programs writing one field at once: the later runs again. The fields of the server have one limit (list_investigations: their weight): delete what you don't need, or close_investigation.

## The answer, loading, waits, errors

### Its time; tasks of MCP
> at 14813, 149 chars, seen; calls (programs/runs): —
> was: It runs for {{time}} at most, sharing the threads of the scans with the programs of all agents. If your client takes tasks of MCP, a call that runs longer than {{taskWithin}} answers by a task (tasks/get); its result is kept {{taskKeep}} after it ends.
A program runs {{time}} at most. A call longer than {{taskWithin}} answers by a task of MCP if your client takes them (tasks/get), kept {{taskKeep}}.

### A log loads after openLog
> at 14963, 201 chars, seen; calls (programs/runs): —
> was: A log loads after openLog returns: its sets hold the records loaded so far, none at first; investigation.log.waitLoaded() before reading all of it
A log loads after openLog returns: its sets hold what is loaded so far. log.waitLoaded() before reading all of it; if it gives false, answer of what is loaded or run again later, not waiting in a loop.

### A log still loading
> at 15165, 147 chars, seen; calls (programs/runs): —
> was: A log still loading is read as far as it is loaded, and the answer says so (whileLoading: the logs read so). For an answer that must cover all of it, call log.waitLoaded() first; if it gives false (60 s past), answer of what is loaded or return log.loading() and run again later, not waiting in a loop. Until a log is loaded a query by time reads all that is loaded, each run anew: once loaded it is quick. A program over a stream may stop because the stream needs the room of the records it reads: run it again, narrower.
An answer over a log still loading says so (whileLoading). A program over a stream may stop when the stream needs the room: run it again, narrower.

### The answer of a set
> at 15313, 154 chars, seen; calls (programs/runs): —
> was: The answer of a set is its count, its first and last records, its records as intervals (for add_finding) and the first `limit` of them, a long text cut at `max_chars` (300): read one record whole with a larger one.
The answer of a set: its count, first and last records, its records as intervals (for add_finding) and the first `limit`; a text cut at `max_chars` (300).

### An answer is JSON of its own form
> at 15468, 96 chars, seen; calls (programs/runs): —
> was: An answer is JSON of its own form (kind, parts, notes, records): in JS the value is as the program made it (c.started, not c.parts.started).
An answer is JSON of its own form (kind, parts, notes); in JS a value is as the program made it.

### What an answer says of its records
> at 15565, 153 chars, seen; calls (programs/runs): —
> was: An answer says for each log the records it was computed over, and those the log has now if it has others; of a log read by a field of a list, a table or spans too, none past those they were found in, so that a program going on from that end misses none; windows of time are of no records and bound none. An error names no ranges. A big answer shows no rows of the later sets, then no later items: return less, or keep it in a field and read it in parts.
An answer names the records of each log it was computed over. A big answer drops its later rows: return less, or keep it in a field and read it in parts.

### After a wait
> at 15719, 214 chars, seen; calls (programs/runs): —
> was: After a wait (waitFirst, waitLoaded, waitRecords) the program sees every log as it is by then: a set described before counts what came since, count() may differ and positions move if the head of a stream went. Numbers, records and tables you got stay as they were, and a set found already (as above) is a list of those records: errors.difference(old) are the errors new since, all.difference(old) every record but those. The range of an answer is of the last read of a log; if it was shorter before a wait, the answer says up to where it was read then: go on from there for what you got before the wait. While it waits the program holds no log: a stream may take the room of its earlier records, and the answer says if some are gone
After a wait (waitFirst, waitLoaded, waitRecords) logs are read as they are by then: a set counts what came since; values you got stay. A stream may drop earlier records while the program waits: the answer says so.

### Errors
> at 15934, 120 chars, seen; calls (programs/runs): —
> was: A wrong argument throws an error the program may catch (e.name === "BadArgument", e.where, e.hint); other errors end it.
A wrong argument throws an error the program may catch (e.name === "BadArgument", e.where, e.hint); other errors end it.
