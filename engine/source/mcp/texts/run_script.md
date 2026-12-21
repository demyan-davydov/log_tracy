Run a JavaScript program over logs, for one answer. Before the first program call describe_script_api for the objects you use (Log, RecordSet…); script_api_overview repeats this text.

A program is a function body ending with `return`: sets, records, times, tables, values, arrays or objects of these. One program a question. Synchronous, no network or files. Return a set, not its array (its count, first records, intervals for add_finding).
Conventions: [from, to); a position below 0 counts from the end; null: none; options last, as an object, (10) its default; a column (Col) is its id or col(id), its value r.values.app; a time is ms since 1970 UTC, a duration ms. A wrong argument throws BadArgument (e.where, e.hint).

```ts
declare const investigation: {[field: string]: any}  // fields stay for later programs
declare function openLog(path: string, format?: string): Log  // log.waitLoaded() before reading all
declare function openLogById(id: number): Log  // of list_tabs
declare function tab(id: number): Tab
declare function col(id: string): Column  // col("level").eq("error"); ids: log.columns()
declare function text(t: Regex | string, c?: {ignoreCase?: boolean}): Predicate  // p.and(q), p.or(q), p.not()
declare function re(pattern: string, flags?: string): Regex
declare function changes(set: RecordSet, o?): object
declare function timeWindow(from: TimeLike, to: TimeLike): Windows
declare function isTimeComparable(a, b): boolean
```

## Question → call
- what started, stopped, changed, went silent: `changes(set, {per: "app"})`
- X with no Y after: `x.notFollowedBy(y, 5000)`; Y with no X before: `y.notPrecededBy(x, 5000)`
- gaps in a periodic message: `set.gapRuns(gapMs)`; an open with no close: `set.blocks(open, close).unclosed()`
- rare messages: `set.topMessages(50, {least: true})`; a message over time: `set.histogram(60000)`
- around X: `other.within(x.around(2000, 2000))`

A program runs {{time}} at most. A call longer than {{taskWithin}} answers by a task of MCP if your client takes them, kept {{taskKeep}}.
