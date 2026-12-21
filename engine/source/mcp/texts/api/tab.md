declare function tab(id: number): Tab  // a tab of the user while shared (numbers only)
interface Tab {filter(): Predicate, selected(): Intervals, anchored(): Intervals, active(): number | null}  // the filter it shows records by, the records selected, anchored, picked last
type Intervals = [from: number, to: number][]  // .hasMore, .count: all; log.recordsAt(s) their records
