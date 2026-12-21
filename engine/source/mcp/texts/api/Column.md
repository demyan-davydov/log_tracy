interface Column {  // each a Predicate; c: {ignoreCase?: boolean}
  eq(v: string | number, c?); ne(v: string | number, c?); in(vs: (string | number)[], c?); contains(v: string, c?); between(min, max); ge(v); le(v); matches(re: Regex)  // between, ge, le: bounds included; a level by name ("warn"), a duration in ms
}
An app is what wrote a record (a process, a service, an ECU's application): col("app"), or tag, process, program, as log.columns() tells.
