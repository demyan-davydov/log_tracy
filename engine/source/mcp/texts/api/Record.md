interface Record {
  number: number  // its number in the log, from 0
  values: {[column: string]: any}  // by the ids of the columns: r.values.payload
  row: {number: number, values: object}
}
