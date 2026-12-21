interface Windows extends Seq<{from: Time, to: Time}> {
  count(): number; at(k: number): {from: Time, to: Time} | null; slice(from: number, to?: number): Windows  // of Seq
}
