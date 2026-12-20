Run a short JavaScript program over logs and get one answer. The program is the body of a function ending with `return` of what you need: sets, records, times, tables, plain values, or arrays and objects of these. One program a question: branch inside it and return everything at once ({total: s.count(), first: s.at(0), top: s.topMessages(5)}). Synchronous, no await; no network, console or files but its logs.
Functions are given as TypeScript declarations, for their types: a program is plain JavaScript. A wrong argument throws BadArgument with a hint.
Conventions: a range [from, to) excludes to; a position below 0 counts from the end; a time is milliseconds since 1970 UTC, a duration milliseconds; null: there is none; options come last, as an object.
interface Seq<T> {  // RecordSet, Table, Spans, Windows
  count(): number
  at(k: number): T | null  // one element, at(-1) the last; walk a set or a table by for…of or map, not at(i) in a loop
  slice(from: number, to?: number): this  // as Array.slice: slice(-10) the last 10
}
Examples:
  return investigation.log = openLog("/logs/a.dlt");
  return investigation.log.records().where(col("level").eq("error").and(text(re("timeout", "i"))));
  const crash = investigation.log.records().first(text(re("FATAL"))).at(0);
  return investigation.log.records().before(crash).last(col("level").eq("error"), 5);
Question → tool. Errors at a steady rate are background: a fault is what changed, stopped or never came; return when your judgement is needed. (`app`: the column of the program, as log.columns() tells: app, tag, process or program)
  what started, stopped, changed, went silent, the first program for a fault: changes(investigation.log.records(), {per: "app"})
  X with no Y after it (a request unanswered, a start not done): x.notFollowedBy(y, 5000); Y with no X before: y.notPrecededBy(x, 5000)
  gaps in a periodic message: set.gapRuns(gapMs); an open with no close: set.blocks(open, close).unclosed()
  the rare messages: set.topMessages(50, {least: true}); a message over time: set.histogram(60000)
  what else happened around X: other.within(x.around(2000, 2000))
declare function openLog(path: string, format?: string): Log  // a log file of this machine (~/ home), its format detected or given by id; not read again if open in Log Tracy; 8 a program at most
declare function changes(set: RecordSet, o?: {per?: string | string[], top?: number}): {records: number, started: Row[], stopped: Row[], changed: Row[], silent: Row[], paused: Row[], restarted: Row[]}
  // the messages (apart for each value of per) a program started (programFirst: it wrote long before) or stopped (programLast: it writes on long after; check these first, at any level), and those spread otherwise than the rest of their program, levels together (at: the record where most, before: its records by at, expected: as its program would give, echoes: others it thinned) (`alike`: others of a program alike, `similar`: templates a word apart), `top` (10) each; the values of per silent before the end (the chattiest first), paused, restarted (a new pid). Each past chance (1 %) for its own steady rate: leads, not verdicts
declare function openLogById(id: number): Log  // the log of a tab (its id in list_tabs) or of an investigation (log.id()); it joins this investigation
declare function tab(id: number): Tab  // a tab of the user while shared (numbers only)
interface Tab {
  filter(): Predicate  // the filter it shows records by
  selectedIndexes(): Intervals  // the records selected
  anchorIndexes(): Intervals  // the records anchored
  activeIndex(): number | null  // the record picked last
}
type Intervals = {first: number, end: number}[]  // end excluded; .hasMore, .count: all; log.recordsAt(s) their records
declare function col(id: string): Column  // a column; log.columns() tells the ids
interface Column {  // c: {ignoreCase?: boolean}
  eq(v: string | number, c?): Predicate
  ne(v: string | number, c?): Predicate
  in(vs: (string | number)[], c?): Predicate
  contains(v: string, c?): Predicate
  range(min: number, max: number): Predicate
  matches(re: Regex): Predicate
}
declare function text(re: Regex): Predicate  // a regular expression in the text of the record
declare function re(pattern: string, flags?: string): Regex  // of the portable dialect; flags i, s, m
interface Predicate { and(q: Predicate): Predicate; or(q: Predicate): Predicate; not(): Predicate }
declare function timeWindow(from: TimeLike, to: TimeLike): Windows  // one window of time, [from, to)
declare function isTimeComparable(a: Log | RecordSet | number, b: Log | RecordSet | number): boolean  // of one log yes; of two only if both are UTC (written in UTC or given a zone): else ask the user the zone of each
interface Log {  // not a set
  records(from?: number, to?: number): RecordSet  // all, or numbered [from, to)
  recordsAt(intervals: {first: number, end: number}[]): RecordSet
  id(): number
  count(): number
  growing(): boolean  // more may come: a stream, a file written on
  firstRecordNumber(): number  // of a stream: those before are gone
  columns(): {id: string, title: string, kind: string, time?: string, values?: string[]}[]
  timeKind(): "absolute" | "local" | "localnoyear" | "sinceboot" | "none"
  loading(): boolean
  waitLoaded(o?: {timeout?: number}): boolean  // waits until it is loaded (ms, 60000 at most and by default); false: the time ran out, or it won't grow
  waitRecords(n: number, o?: {timeout?: number}): boolean  // waits for the records up to #n-1
  setTimeZone(minutes: number | null): void  // the zone its times are written in, minutes east of UTC (120: UTC+2; null: as the log says); from then on, in the investigation, its times are UTC by it. Ask the user, don't guess
  timeZone(): number | null  // minutes east of UTC; 0: written in UTC; null: a local time with none given
  attachments(): Attachment[]  // the files sent inside a DLT log ([] for other formats)
  openAttachment(id: number, format?: string): Log  // that file as a log (one of the 8); not an archive or a file still sending
}
interface Attachment { id: number, name: string, size: number, state: "complete" | "incomplete" | "sending" | "failed", record: number, lastRecord: number, kind: string, logFormat: string }
A record set is a description: nothing is read until a value is asked, then the whole chain at once: where(p).count() builds no list, slice(0, 5) stops at the fifth record. known.where(p) reads the records of known alone.
A record set is walked as an array: for (const r of set.slice(0, 50)), set.toArray(), map, filter, length; a big one by parts with slice().
interface Record {
  record: number  // its number in the log
  values: {[column: string]: any}  // by the ids of the columns: r.values.payload
  row: {record: number, values: object}
}
interface RecordSet extends Seq<Record> {  // an array too: for (const r of set), map, filter, length
  where(p: Predicate): RecordSet
  first(n?: number): RecordSet  // the first n (1)
  first(p: Predicate, n?: number): RecordSet  // the first n that p matches; the scan stops there
  last(n?: number): RecordSet  // the last n (1)
  last(p: Predicate, n?: number): RecordSet  // the last n that p matches
  after(r: Record | number): RecordSet  // the records after r (a record or its number in the log), not r
  before(r: Record | number): RecordSet  // the records before r, not r
  records(from: number, to: number): RecordSet  // those numbered [from, to) in the log
  rank(r: Record | number): number | null  // the position of r in the set
  union(b: RecordSet): RecordSet  // of one log (relate two logs by time)
  intersection(b: RecordSet): RecordSet
  difference(b: RecordSet): RecordSet  // in this set, not in b
  snapshot(): RecordSet  // the records read now, fixed
  toArray(): Record[]
  log(): Log
  waitFirst(o?: {timeout?: number}): Record | null  // the first record, waiting for one to be written (a stream); null: the time ran out. errors.after(seen).waitFirst(): the next one. Not of a set found already or cut
}
interface RecordSet {
  topMessages(n: number, o?: {per?: string | string[], least?: boolean, from?: number}): Table<{template: string, count: number, records: RecordSet, filled: string, varying: string}>
    // the n most frequent messages, numbers, hex and base64 as # ("retry # of #"); least: the rarest (often the one); per: "app" or ["ecu", "app"]: counted apart for each value, n rows in all; from: first rank; a page may come short: go on while from < t.total
    // filled: the template with its values: one as it is, up to 8 {0|5}, more #; varying: "#2: >8 values, 3..42000"
  histogram(stepMs: number, o?: {origin?: TimeLike}): Table<{time: Time | number, count: number}>  // records a step, the steps with records; from the first record, or from origin (0: midnight UTC)
  groupBy(key: string | string[]): Table<Row>  // a row a value of the columns ("app", ["ecu", "app"]): its fields col.<id>, count, records; no key: a last row
  groupBy(re: Regex, group: number | string, o?: {column?: string}): Table<Row>  // a row a value of the group: groupBy(re("user=(\\w+)"), 1)
  distinct(key: string | string[] | Regex, group?: number | string, o?: {column?: string}): Table<Row>  // as groupBy, rows without records
  materialize(columns?: string[]): Table<Row>  // a row a record: record and the values of these columns (all if none); {{tableRows}} records at most: slice() more
  extract(re: Regex, group: number | string, o?: {column?: string}): Table<{record: number, value: string}>  // a row a record the group is found in; {{tableRows}} at most
}
interface Table<Row> extends Seq<Row> {  // an array too: for (const row of t), t.map, t.filter, t.length; row["col.app"], row.count, row.records (a record set, not a number), row.first, row.last (record numbers)
  sortBy(field: string, o?: {descending?: boolean}): Table<Row>  // stable, no value last: sortBy("count", {descending: true}).slice(0, 10)
}
interface Time {}  // shown as ISO text of UTC, with the methods of a string (t.slice(11, 19)); in arithmetic milliseconds since 1970: t2 - t1, +t; compare +t1 === +t2
type TimeLike = Time | number | Date  // ms since 1970 UTC; a Date of a string needs its zone (Z, +02:00)
interface RecordSet {
  firstTimeUtc(): Time | null  // of the first record with a time; null for a log with a time since boot alone
  lastTimeUtc(): Time | null
  timeExtentUtc(): {min: Time, max: Time, from: number, to: number} | null  // min, max: the least and the most time of all the records (a glued log goes back in time); from, to: the records of the log read
  firstBootTimeMs(): number | null  // ms since boot, of a log that has it (dmesg, the timestamp of DLT); each ECU of DLT counts from its own start: narrow to one first
  lastBootTimeMs(): number | null
  timeRange(from: TimeLike, to: TimeLike): RecordSet  // the records with a time in [from, to), UTC: timeRange(t, +t + 5000)
  timeRangeBootMs(from: number, to: number): RecordSet  // as timeRange, in ms since boot
}
Answers write the times of records in the zone of the user with its offset; the times of a program and of tables are UTC, durations ms.
Times of two logs relate only as isTimeComparable says; else the answer says so.
interface RecordSet {  // y and windows of any log, by time
  precededBy(y: RecordSet, dtMs: number): RecordSet  // the records with one of y at most dtMs before
  followedBy(y: RecordSet, dtMs: number): RecordSet  // the records with one of y at most dtMs after
  notPrecededBy(y: RecordSet, dtMs: number): RecordSet  // the records with none of y dtMs before
  notFollowedBy(y: RecordSet, dtMs: number): RecordSet  // the records with none of y dtMs after: requests.notFollowedBy(answers, 2000)
    // of a log still written, records too recent to tell are left out ({undecided: true} third gives them)
  around(beforeMs: number, afterMs: number): Windows  // [t - beforeMs, t + afterMs) around each record, overlapping ones joined
  within(w: Windows): RecordSet  // the records with a time in the windows: other.records().within(restarts.around(5000, 5000))
  clockOffsets(b: RecordSet): Table<{pairs: number, median: number, q1: number, q3: number, min: number, max: number}>  // the records of one event in two logs: how far the clock of b is from this one, ms (whole hours: a zone); the event rarer than the offset
}
interface Windows extends Seq<{from: Time, to: Time}> {}
interface RecordSet {
  blocks(open: Predicate, close: Predicate, o?: {key?: string | string[] | Regex, group?: number | string, column?: string, maxSpanMs?: number}): Spans
    // from a record open matches to one close matches, nested ones deeper; key pairs the records of one value: blocks(text(re("req id=")), text(re("resp id=")), {key: re("id=(\\d+)"), group: 1, maxSpanMs: 2000}).overLimit()
  gapRuns(gapMs: number, o?: {key?: string | string[] | Regex, group?: number | string, column?: string}): Spans  // runs of records at most gapMs apart (for each value of the key apart)
  within(s: Spans): RecordSet  // the records inside the spans (of its log)
}
interface Spans extends Seq<Span> {
  unclosed(): Spans  // not closed by the end of the log
  orphans(): Spans  // closings with no opening
  overLimit(): Spans  // longer than maxSpanMs
  atDepth(min: number, max: number): Spans  // nested min to max deep (0: in none)
  starts(): RecordSet  // their first records
  ends(): RecordSet  // their last records
  durations(): Table<Row>  // log, first, length, start, duration, status, depth, the fields of the key; {{tableRows}} at most; call it once
  overlapping(t: Spans): Spans  // the spans sharing a time with a span of t (of any log)
  containing(t: Spans): Spans  // the spans containing a span of t
  during(t: Spans): Spans  // the spans within a span of t
  windows(): Windows  // their windows of time, joined: other.records().within(sessions.windows())
}
interface Span { first: number, length: number, start: Time | number, duration: number, status: "closed" | "unclosed" | "orphanClose" | "overLimit", depth: number }  // the records [first, first + length); ms
In a log still written an unclosed block may close and a run go on: the answer says so.
A program runs in an investigation (create_investigation first, one a question): `investigation` is its object, whose fields are kept between its programs.
A log opened is the investigation's until close_log or close_investigation: keep it in a field (investigation.ecu = openLog(path)).
investigation.errors = set keeps a value for later programs; the fields are saved as the program ends well, all at once; delete investigation.x deletes. A set kept follows its log: read again, it has new records too (to compare: investigation.old = errors.snapshot(), then errors.difference(investigation.old)). Sets, records, spans and tables of sets go stale when their log is let go or read anew: find them again; plain values, times and windows outlive it. Two programs writing one field at once: the later runs again. The fields of the server have one limit (list_investigations: their weight): delete what you don't need, or close_investigation.
A program runs {{time}} at most. A call longer than {{taskWithin}} answers by a task of MCP if your client takes them (tasks/get), kept {{taskKeep}}.
A log loads after openLog returns: its sets hold what is loaded so far. log.waitLoaded() before reading all of it; if it gives false, answer of what is loaded or run again later, not waiting in a loop.
An answer over a log still loading says so (whileLoading). A program over a stream may stop when the stream needs the room: run it again, narrower.
The answer of a set: its count, first and last records, its records as intervals (for add_finding) and the first `limit`; a text cut at `max_chars` (300).
An answer is JSON of its own form (kind, parts, notes); in JS a value is as the program made it.
An answer names the records of each log it was computed over. A big answer drops its later rows: return less, or keep it in a field and read it in parts.
After a wait (waitFirst, waitLoaded, waitRecords) logs are read as they are by then: a set counts what came since; values you got stay. A stream may drop earlier records while the program waits: the answer says so.
A wrong argument throws an error the program may catch (e.name === "BadArgument", e.where, e.hint); other errors end it.
