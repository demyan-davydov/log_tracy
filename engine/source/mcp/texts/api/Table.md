interface Table<T> extends Seq<T> {  // an array of rows too: for…of, map, filter, length, rows (an array); row.count, row.values.app; a row with records (a set) has first and last: the numbers of its first and last records
  count(): number; at(k: number): T | null; slice(from: number, to?: number): Table<T>  // of Seq
  total: number  // of a page (from), sorted too: the rows of the whole list; of a slice its own
  sortBy(field: string, o?: {descending?: boolean}): Table<T>  // stable, no value last: sortBy("count", {descending: true}).slice(0, 10), sortBy("values.app")
}
