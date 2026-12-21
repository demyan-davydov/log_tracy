interface Record {
  record: number  // its number in the log
  values: {[column: string]: any}  // by the ids of the columns: r.values.payload
  row: {record: number, values: object}
}
