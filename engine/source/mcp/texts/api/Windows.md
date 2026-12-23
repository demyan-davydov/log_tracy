interface Windows extends Seq<{from: Time | number, to: Time | number}> {  // a number: ms since boot, of a log with that time alone
  count(): number; at(k: number): {from, to} | null; slice(from: number, to?: number): Windows  // of Seq
}
