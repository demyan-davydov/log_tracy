interface Spans extends Seq<Span> {
  count(): number; at(k: number): Span | null; slice(from: number, to?: number): Spans  // of Seq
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
