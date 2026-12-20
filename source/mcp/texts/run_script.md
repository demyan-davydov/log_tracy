Run a short JavaScript program over logs and get one answer. The program is the body of a function ending with `return` of what you need: sets, records, times, tables, plain values, or arrays and objects of these. One program a question: branch inside it and return everything at once ({total: s.count(), first: s.at(0), top: s.topMessages(5)}). Synchronous, no await; no network, console or files but its logs.
Functions are given as TypeScript declarations, for their types: a program is plain JavaScript. A wrong argument throws BadArgument with a hint.
Conventions: a range [from, to) excludes to, first and last are both in; a position (at, slice, indexOf, from) is in the set, below 0 counting from the end; a record number is in its log (after(r), records(from, to), first, last of rows); (10) after an option: its default; null: there is none; options come last, as an object; a column (Col) is its id or col(id); the values of columns are under values: r.values.app, row.values.app. An app is what wrote a record (a process, a service, an ECU's application): col("app"), or tag, process, program, as log.columns() tells.
A time is milliseconds since 1970 UTC, a duration milliseconds:
interface Time {}  // shown as ISO text of UTC, with the methods of a string (t.slice(11, 19)); in arithmetic ms: t2 - t1, +t; compare +t1 === +t2
type TimeLike = Time | number | Date  // ms since 1970 UTC; a Date of a string needs its zone (Z, +02:00)
A program runs in an investigation (create_investigation first, one a question): `investigation` is its object, its fields kept for later programs as one ends well (investigation.errors = set; delete investigation.x). A log opened is the investigation's until close_log or close_investigation: keep it in a field (investigation.log = openLog(path)). A set kept follows its log (investigation.old = errors.snapshot(), then errors.difference(investigation.old)); sets and records go stale when their log is let go or read anew, plain values and times don't. Two programs writing one field: the later runs again. Fields weigh against one limit (list_investigations): delete what you don't need.
interface Seq<T> {  // RecordSet, Table, Spans, Windows
  count(): number
  at(k: number): T | null  // one element, at(-1) the last; not at(i) in a loop
  slice(from: number, to?: number): this  // as Array.slice: slice(-10) the last 10
}
Examples:
  return investigation.log = openLog("/logs/a.dlt");
  return investigation.log.records().where(col("level").eq("error").and(text("timeout", {ignoreCase: true})));
  const crash = investigation.log.records().firstWhere(text("FATAL")).at(0);
  return investigation.log.records().before(crash).lastWhere(col("level").eq("error"), 5);
Question → tool. Errors at a steady rate are background: a fault is what changed, stopped or never came; return when your judgement is needed.
  what started, stopped, changed, went silent, the first app for a fault: changes(investigation.log.records(), {per: "app"})
  X with no Y after it (a request unanswered, a start not done): x.notFollowedBy(y, 5000); Y with no X before: y.notPrecededBy(x, 5000)
  gaps in a periodic message: set.gapRuns(gapMs); an open with no close: set.blocks(open, close).unclosed()
  the rare messages: set.topMessages(50, {least: true}); a message over time: set.histogram(60000)
  what else happened around X: other.within(x.around(2000, 2000))
declare function openLog(path: string, format?: string): Log  // a log file of this machine (~/ home), its format detected or given by id; not read again if open in Log Tracy; 8 a program at most
declare function openLogById(id: number): Log  // the log of a tab (its id in list_tabs) or of an investigation (log.id()); it joins this investigation
interface Log {  // not a set
  records(from?: number, to?: number): RecordSet  // all, numbered [from, to), or from on
  recordsAt(intervals: [from: number, to: number][]): RecordSet
  id(): number
  count(): number
  columns(): {id: string, title: string, kind: string, time?: string, values?: string[]}[]
  timeKind(): "absolute" | "local" | "localnoyear" | "sinceboot" | "none"
  growing(): boolean  // more may come: a stream, a file written on
  firstRecordNumber(): number  // of a stream: those before are gone
}
declare function changes(set: RecordSet, o?: {per?: Col | Col[], top?: number}): {count: number, started, stopped, changed, silent, paused, restarted: object[]}
  // by app (per: apart for each value, row.values.app), top (10) rows a kind; count: of the set. started: messages its app began (appFirst: it wrote long before); stopped: ended (appLast: it writes on long after), check these first, at any level; changed: spread otherwise than the rest of its app, levels together (at: the record where most, before: its records by at, expected: as its app would give, echoes: others it thinned); rows: template, count, first, last, alike (its app's alike), similar (a word apart); apps: silent before the end {count, silentForMs, last}, paused {count, pausedForMs, usualGapMs, resumedAt: Record}, restarted {pid, wasPid, lastOfOld, firstOfNew: Record}. Each past chance (1 %) for its steady rate: leads, not verdicts
declare function col(id: string): Column  // a column; log.columns() tells the ids
interface Column {  // each a Predicate; c: {ignoreCase?: boolean}
  eq(v: string | number, c?); ne(v: string | number, c?); in(vs: (string | number)[], c?); contains(v: string, c?); between(min, max); ge(v); le(v); matches(re: Regex)  // between, ge, le: bounds included; a level by name ("warn"), a duration in ms
}
declare function text(t: Regex | string, c?: {ignoreCase?: boolean}): Predicate  // in the text of the record: a regular expression, or a string as it is
declare function re(pattern: string, flags?: string): Regex  // of the portable dialect; flags i, s, m; /…/i too. A Regex is a Predicate too: text(re)
interface Predicate { and(q: Predicate): Predicate; or(q: Predicate): Predicate; not(): Predicate }
interface Record {
  record: number  // its number in the log
  values: {[column: string]: any}  // by the ids of the columns: r.values.payload
  row: {record: number, values: object}
}
A record set is a description: nothing is read until a value is asked, then the whole chain at once: where(p).count() builds no list, slice(0, 5) stops at the fifth record. known.where(p) reads the records of known alone.
A set is an array too (for…of, map, filter, length, toArray()) of {{tableRows}} records at most: a big one by parts with slice(), and to count by time histogram(), by value groupBy() or topMessages(), not a loop.
interface RecordSet extends Seq<Record> {
  where(p: Predicate): RecordSet
  first: number | null  // the number of its first record, as a row's first
  last: number | null
  firstWhere(p: Predicate, n?: number): RecordSet  // the first n (1) that p matches; the scan stops there
  lastWhere(p: Predicate, n?: number): RecordSet  // the last n (1) that p matches
  after(r: Record | number): RecordSet  // the records after r (or its number), not r
  before(r: Record | number): RecordSet
  records(from: number, to?: number): RecordSet  // those numbered [from, to), or from on
  indexOf(r: Record | number): number  // the position of r, -1 if not in the set
  union(b: RecordSet): RecordSet  // of one log (relate two logs by time)
  intersection(b: RecordSet): RecordSet
  difference(b: RecordSet): RecordSet  // in this set, not in b
  snapshot(): RecordSet  // the records read now, fixed
  toArray(): Record[]
  log(): Log
}
interface RecordSet {  // aggregates
  topMessages(n: number, o?: {per?: Col | Col[], least?: boolean, from?: number}): Table<{template, count, records: RecordSet, first, last, filled, varying}>
    // the n most frequent messages, numbers, hex and base64 as # ("retry # of #"); least: the rarest (often the one); per: "app" or ["ecu", "app"]: apart for each value (row.values), n rows in all; from: first rank; a page may come short: go on while from < t.total
    // filled: the template with its values: one as it is, up to 8 {0|5}, more #; varying: "#2: >8 values, 3..42000"
  histogram(stepMs: number, o?: {origin?: TimeLike}): Table<{time: Time | number, count}>  // records a step, the steps with records; from the first record, or from origin (0: midnight UTC)
  groupBy(key: Col | Col[]): Table<{values, count, records: RecordSet, first, last}>  // a row a value of the columns ("app", ["ecu", "app"]); no key: a last row
  groupBy(re: Regex, group: number | string, o?: {column?: Col}): Table<{value, count, records: RecordSet, first, last}>  // a row a value of the group: groupBy(re("user=(\\w+)"), 1)
  distinct(key: Col | Col[] | Regex, group?: number | string, o?: {column?: Col}): Table  // as groupBy, rows without records
  select(columns?: Col[]): Table<{record, values}>  // a row a record and the values of these columns (all if none); {{tableRows}} records at most: slice() more
  extract(re: Regex, group: number | string, o?: {column?: Col}): Table<{record, value}>  // a row a record the group is found in; {{tableRows}} at most
}
interface Table<T> extends Seq<T> {  // an array of rows too: for…of, map, filter, length, rows (an array); row.count, row.values.app; a row with records (a set) has first and last: the numbers of its first and last records
  total: number  // of a page (from): the rows of the whole list
  sortBy(field: string, o?: {descending?: boolean}): Table<T>  // stable, no value last: sortBy("count", {descending: true}).slice(0, 10), sortBy("values.app")
}
interface RecordSet {  // time
  firstTimeUtc(): Time | null  // of the first record with a time; null for a log with a time since boot alone
  lastTimeUtc(): Time | null
  timeExtentUtc(): {min: Time, max: Time, first: number, last: number} | null  // the least and the most time of all the records (a glued log goes back in time); first, last: the records read
  timeRange(from: TimeLike, to: TimeLike): RecordSet  // the records with a time in [from, to), UTC: timeRange(t, +t + 5000)
  firstBootMs(): number | null  // ms since boot, of a log that has it (dmesg, the timestamp of DLT); each ECU of DLT counts from its own start: narrow to one first
  lastBootMs(): number | null
  timeRangeBootMs(from: number, to: number): RecordSet  // as timeRange, in ms since boot
}
Answers write the times of records in the zone of the user with its offset; the times of a program and of tables are UTC, durations ms.
declare function timeWindow(from: TimeLike, to: TimeLike): Windows  // one window of time, [from, to)
declare function isTimeComparable(a: Log | RecordSet | number, b: Log | RecordSet | number): boolean  // of one log yes; of two only if both are UTC (written so or given a zone): else ask the user the zone of each
interface RecordSet {  // y and windows of any log, by time
  precededBy(y: RecordSet, dtMs: number): RecordSet  // the records with one of y at most dtMs before
  followedBy(y: RecordSet, dtMs: number): RecordSet  // the records with one of y at most dtMs after
  notPrecededBy(y: RecordSet, dtMs: number): RecordSet  // the records with none of y dtMs before
  notFollowedBy(y: RecordSet, dtMs: number): RecordSet  // the records with none of y dtMs after: requests.notFollowedBy(answers, 2000)
    // of a log still written, records too recent to tell are left out ({undecided: true} third gives them)
  around(beforeMs: number, afterMs: number): Windows  // [t - beforeMs, t + afterMs) around each record, overlapping ones joined
  within(w: Windows): RecordSet  // the records with a time in the windows: other.records().within(restarts.around(5000, 5000))
  clockOffsets(b: RecordSet): Table<{pairs, median, q1, q3, min, max}>  // the records of one event in two logs: how far the clock of b is from this one, ms (whole hours: a zone); the event rarer than the offset
}
interface Windows extends Seq<{from: Time, to: Time}> {}
interface RecordSet {
  blocks(open: Predicate, close: Predicate, o?: {key?: Col | Col[] | Regex, group?: number | string, column?: Col, maxSpanMs?: number}): Spans
    // from a record open matches to one close matches, nested ones deeper; key pairs the records of one value: blocks(text(re("req id=")), text(re("resp id=")), {key: re("id=(\\d+)"), group: 1, maxSpanMs: 2000}).overLimit()
  gapRuns(gapMs: number, o?: {key?: Col | Col[] | Regex, group?: number | string, column?: Col}): Spans  // runs of records at most gapMs apart (for each value of the key apart)
  within(s: Spans): RecordSet  // the records inside the spans (of its log)
}
interface Spans extends Seq<Span> {
  unclosed(): Spans  // not closed by the end of the log; in a log still written it may close, a run go on
  orphans(): Spans  // closings with no opening
  overLimit(): Spans  // longer than maxSpanMs
  atDepth(min: number, max: number): Spans  // nested min to max deep (0: in none)
  starts(): RecordSet  // their first records
  ends(): RecordSet  // their last records
  durations(): Table<Span>  // with log and the key (row.values, or value); {{tableRows}} at most; call it once
  overlapping(t: Spans): Spans  // the spans sharing a time with a span of t (of any log)
  containing(t: Spans): Spans  // the spans containing a span of t
  during(t: Spans): Spans  // the spans within a span of t
  windows(): Windows  // their windows of time, joined: other.records().within(sessions.windows())
}
interface Span { from, to, startTime: Time | number, durationMs, status: "closed" | "unclosed" | "orphanClose" | "overLimit", depth }  // the records [from, to); startTime ms since boot of such a log
The answer of a set: its count, first and last records, its records as intervals (for add_finding) and the first `limit`, texts cut at `max_chars` (300): return a set, not its array. An answer is JSON (kind, parts, notes), names the records of each log it was computed over, and drops the later rows of a big one: return less, or keep it in a field and read it in parts.
A program runs {{time}} at most. A call longer than {{taskWithin}} answers by a task of MCP if your client takes them (tasks/get), kept {{taskKeep}}.
A log loads after openLog returns: its sets hold what is loaded so far, and an answer over it says so (whileLoading). log.waitLoaded() before reading all of it; if it gives false, answer of what is loaded or run again later, not waiting in a loop.
interface Log {  // loading, zones, files
  loading(): boolean
  waitLoaded(o?: {timeoutMs?: number}): boolean  // waits until it is loaded (ms, 60000 at most and by default); false: the time ran out, or it won't grow
  waitRecords(n: number, o?: {timeoutMs?: number}): boolean  // waits for the records up to #n-1
  setTimeZone(minutes: number | null): void  // the zone its times are written in, minutes east of UTC (120: UTC+2; null: as the log says), for the investigation. Ask the user, don't guess
  timeZone(): number | null  // minutes east of UTC; 0: written in UTC; null: a local time with none given
  attachments(): {id, name, size, state: "complete" | "incomplete" | "sending" | "failed", record, lastRecord, kind, logFormat}[]  // the files sent inside a DLT log
  openAttachment(id: number, format?: string): Log  // that file as a log (one of the 8); not an archive or a file still sending
}
interface RecordSet {
  waitFirst(o?: {timeoutMs?: number}): Record | null  // the first record, waiting for one (a stream); null: the time ran out. errors.after(seen).waitFirst(): the next. Not of a set found already or cut
}
After a wait logs are read as they are by then: a set counts what came since; values you got stay. A stream may drop earlier records while the program waits, or stop a program when it needs the room: the answer says so; run it again, narrower.
declare function tab(id: number): {filter(): Predicate, selected(): Intervals, anchored(): Intervals, active(): number | null}  // a tab of the user while shared (numbers only): the filter it shows records by, the records selected, anchored, picked last
type Intervals = [from: number, to: number][]  // .hasMore, .count: all; log.recordsAt(s) their records
A wrong argument throws an error the program may catch (e.name === "BadArgument", e.where, e.hint); other errors end it.
