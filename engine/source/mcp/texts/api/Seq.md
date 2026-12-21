interface Seq<T> {  // RecordSet, Table, Spans, Windows
  count(): number
  at(k: number): T | null  // one element, at(-1) the last; not at(i) in a loop
  slice(from: number, to?: number): this  // as Array.slice: slice(-10) the last 10
}
