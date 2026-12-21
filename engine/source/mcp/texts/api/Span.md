interface Span { from, to, startTime: Time | number, durationMs, status: "closed" | "unclosed" | "orphanClose" | "overLimit", depth }  // the records [from, to); startTime ms since boot of such a log
