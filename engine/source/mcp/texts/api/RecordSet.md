A record set is a description: nothing is read until a value is asked, then the whole chain at once: where(p).count() builds no list, slice(0, 5) stops at the fifth record. known.where(p) reads the records of known alone.
A set is an array too (for…of, map, filter, length, toArray()) of {{tableRows}} records at most: a big one by parts with slice(), and to count by time histogram(), by value groupBy() or topMessages(), not a loop.
interface RecordSet extends Seq<Record> {
  count(): number; at(k: number): Record | null; slice(from: number, to?: number): RecordSet  // of Seq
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
  changes(o?: {per?: Col | Col[] | null, top?: number}): {per: string[], count: number, started, stopped, changed, silent, paused, restarted: object[]}  // what started, stopped, changed, went silent
    // apart for each app: per is log.appColumn() by default (row.values.app), other columns, or null: the whole set as one app; top (5) rows a kind; count: of the set. nearby, of the 3 strongest started, stopped, changed: {before, after}, "number text" of the records of its app up to the change and from it on: compare them, what does the app no longer get or do? started: messages its app began (appFirst: it wrote long before); stopped: ended (appLast: it writes on long after), check these first, at any level; changed: spread otherwise than the rest of its app, levels together (at: the record where most, before: its records by at, expected: as its app would give, echoes: others it thinned); rows: template, count, first, last, alike (its app's alike), similar (how many more messages are in the row, a word apart: that word is * in template); apps (silent, paused: none in a log without time): silent before the end {count, silentForMs, last}, paused {count, pausedForMs, usualGapMs, resumedAt: Record}, restarted {pid, wasPid, lastOfOld, firstOfNew: Record}. Each past chance (1 %) for its steady rate: leads, not verdicts
  topMessages(n: number, o?: {per?: Col | Col[], least?: boolean, from?: number}): Table<{template, count, records: RecordSet, first, last, filled, varying}>
    // the n most frequent messages, numbers, hex and base64 as # ("retry # of #"); least: the rarest (often the one); per: "app" or ["ecu", "app"]: apart for each value (row.values), n rows in all; from: first rank; a page may come short: go on while from < t.total
    // filled: the template with its values: one as it is, up to 8 {0|5}, more #; varying: "#2: >8 values, 3..42000"
  histogram(stepMs: number, o?: {origin?: TimeLike}): Table<{time: Time | number, count}>  // records a step, the steps with records; from the first record, or from origin (0: midnight UTC)
  groupBy(key: Col | Col[]): Table<{values, count, records: RecordSet, first, last}>  // a row a value of the columns ("app", ["ecu", "app"]); no key: a last row
  groupBy(re: Regex, group: number | string, o?: {column?: Col}): Table<{value, count, records: RecordSet, first, last}>  // a row a value of the group: groupBy(re("user=(\\w+)"), 1)
  distinct(key: Col | Col[] | Regex, group?: number | string, o?: {column?: Col}): Table  // as groupBy, rows without records
  select(columns?: Col[]): Table<{number: number, values}>  // a row a record: its number in the log and the values of these columns (all if none); {{tableRows}} records at most: slice() more
  extract(re: Regex, group: number | string, o?: {column?: Col}): Table<{number: number, value}>  // a row a record the group is found in; {{tableRows}} at most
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
interface RecordSet {
  blocks(open: Predicate, close: Predicate, o?: {key?: Col | Col[] | Regex, group?: number | string, column?: Col, maxSpanMs?: number}): Spans
    // from a record open matches to one close matches, nested ones deeper; key pairs the records of one value: blocks(text(re("req id=")), text(re("resp id=")), {key: re("id=(\\d+)"), group: 1, maxSpanMs: 2000}).overLimit()
  gapRuns(gapMs: number, o?: {key?: Col | Col[] | Regex, group?: number | string, column?: Col}): Spans  // runs of records at most gapMs apart (for each value of the key apart)
  within(s: Spans): RecordSet  // the records inside the spans (of its log)
}
interface RecordSet {
  waitFirst(o?: {timeoutMs?: number}): Record | null  // the first record, waiting for one (a stream); null: the time ran out. errors.after(seen).waitFirst(): the next. Not of a set found already or cut
}
