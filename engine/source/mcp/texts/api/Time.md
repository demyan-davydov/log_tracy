A time is milliseconds since 1970 UTC, a duration milliseconds:
interface Time {}  // shown as ISO text of UTC, with the methods of a string (t.slice(11, 19)); in arithmetic ms: t2 - t1, +t; compare +t1 === +t2
type TimeLike = Time | number | Date  // ms since 1970 UTC; a Date of a string needs its zone (Z, +02:00)
Answers write the times of records in the zone of the user with its offset; the times of a program and of tables are UTC, durations ms.
