Run a JavaScript program over logs, for one answer.

Sets of records are queried SQL-like, but this is not SQL; a loop over records is slow and takes 1000 at most. You MUST call describe_script_api before your first program and use only the calls it declares:
- changes: what started, stopped, changed or went silent
- Log: its records, loading, time zones, files inside
- RecordSet: filter, group, count, rare messages, histogram; a request with no answer, gaps in a periodic message, an open with no close, what is around a record
- Table, Record, Spans, Windows: what these give

A program is a function body ending with `return`: sets, records, times, tables, values, arrays or objects of these. One program a question. Synchronous. Return a set, not its array (its count, first records, intervals for add_finding).
Conventions: [from, to); a position below 0 counts from the end; null: none; options last, as an object, (10) its default; a column (Col) is its id or col(id), its value r.values.app; a time is ms since 1970 UTC, a duration ms. A wrong argument throws BadArgument (e.where, e.hint).

```ts
declare const investigation: {[field: string]: any}  // fields stay for later programs
declare function openLog(path: string, format?: string): Log
declare function openLogById(id: number): Log  // of list_tabs
declare function tab(id: number): Tab
declare function col(id: string): Column  // col("level").eq("error"); ids: log.columns()
declare function text(t: Regex | string, c?: {ignoreCase?: boolean}): Predicate  // p.and(q), p.or(q), p.not()
declare function re(pattern: string, flags?: string): Regex
declare function changes(set: RecordSet, o?): object  // what started, stopped, changed, went silent: changes(set, {per: "app"})
declare function timeWindow(from: TimeLike, to: TimeLike): Windows
declare function isTimeComparable(a, b): boolean
```

A program runs {{time}} at most. A call longer than {{taskWithin}} answers by a task of MCP if your client takes them, kept {{taskKeep}}.
