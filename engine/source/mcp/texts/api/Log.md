interface Log {  // not a set
  records(from?: number, to?: number): RecordSet  // all, numbered [from, to), or from on
  recordsAt(intervals: [from: number, to: number][]): RecordSet
  id(): number
  count(): number
  columns(): {id: string, title: string, kind: string, time?: string, values?: string[]}[]
  appColumn(): string | null  // the id of the column of the app that wrote a record: "app" of DLT and syslog, "tag" of logcat; null: the log has none
  timeKind(): "absolute" | "local" | "localnoyear" | "localnodate" | "sinceboot" | "none"  // "localnodate": a time of day; days counted from the first record, dated 2000-01-01, not written in its text. "localnoyear": years counted from the first record, dated from 2000, 366 days each: take a date from the text of a record, a Time may be days off after the first year. So the times of two such logs may be a year or a day apart
  growing(): boolean  // more may come: a stream, a file written on
  firstRecordNumber(): number  // of a stream: those before are gone
}
A log loads after openLog returns: its sets hold what is loaded so far, and an answer over it says so (whileLoading). log.waitLoaded() before reading all of it; if it gives false, answer of what is loaded or run again later, not waiting in a loop.
interface Log {  // loading, zones, files
  loading(): boolean
  waitLoaded(o?: {timeoutMs?: number}): boolean  // waits until it is loaded (ms, 60000 at most and by default); false: the time ran out, or it won't grow
  waitRecords(n: number, o?: {timeoutMs?: number}): boolean  // waits for the records up to #n-1
  setTimeZone(minutes: number | null): void  // the zone its times are written in, minutes east of UTC (120: UTC+2; null: as the log says), for the investigation. Ask the user, don't guess
  timeZone(): number | null  // minutes east of UTC; 0: written in UTC; null: a local time with none given
  attachments(): {id, name, size, state: "complete" | "incomplete" | "sending" | "failed", firstRecordNumber, lastRecordNumber, kind, logFormat}[]  // the files sent inside a DLT log
  openAttachment(id: number, format?: string): Log  // that file as a log (one of the 8 logs a program opens); not an archive or a file still sending
}
After a wait logs are read as they are by then: a set counts what came since; values you got stay. A stream may drop earlier records while the program waits, or stop a program when it needs the room: the answer says so; run it again, narrower.
