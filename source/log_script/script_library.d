//! The functions of JS every program has, written in JS over the calls of the record sets: run before the
//! program, in its context (an experiment of mcp-assist: what proves useful moves into the engine)
module log_script.script_library;

//! changes(set, {per, slices, top}): what changes in a set over its course, for a model looking for a fault in a
//! log whose steady messages are its background. The set is cut into `slices` parts of as many records each; a
//! message (a template of topMessages, apart for each value of the column `per`) is
//! - "started": none long before it, then at its own pace (the mean gap of its records) to the end of the set, in a
//!   program that wrote before it; alone (no more than two messages of its program start near it: many at once
//!   are a phase of the program); of the level warn or louder when the set has levels;
//! - "stopped": at its own pace from the start of the set, then none far longer than its gap while its program
//!   goes on; alone likewise;
//! - "changed": its count per part far from even (chi-square by part over the parts).
//! Started and stopped go by the first and last records of each message over the whole set, so a rare one counts
//! (turnstone of mcp-eval: 20 timeouts in 1.3 million records, missed by counts of parts), and a message is judged
//! by its own pace, not by parts of the set: news near the end of a set (a stream) counts; they are ranked by how
//! unlikely so late a start (early a stop) is for a message spread evenly: (1 - f)^c of its c records after the
//! point f. A message with fewer than 3 records is in none.
//! A value of `per` is "silent" when its last record is long before the end of the set, "paused" when it writes
//! often and goes quiet far longer than its usual gap, then goes on, "restarted" when it has more than one process
//! (a column pid). A row of started or stopped: the value of `per`, its level, template, count, the numbers of its
//! first and last records, how many messages of the program start (stop) with it, how many a word apart from it
//! (`similar`: four hosts that stop answering are one row, its count and records theirs all; redstart, wheatear of
//! mcp-eval), the first record of its program (started: `programFirst`) or the last (stopped: `programLast`); one of
//! changed: its counts by
//! part and its first and last records, how many are alike (in the same parts: a burst writes many, shown as
//! one). The `top` strongest of each kind, strongest first.
enum string scriptLibrary = q{
// changes is the one name the library gives a program; its helpers stay inside
var changes = (function () {
// The messages of `set` (apart for each value of `per`) that started or stopped in it, `top` of each, of `total`
// records: by the first and last records of each message over the whole set (see changes)
function startsAndStops(set, per, total, top) {
    const kept = 20000, pace = 3, loudLevels = ["fatal", "error", "warn"];
    const leveled = set.log().columns().some(c => c.id === "level");
    const t = set.topMessages(kept, per ? {per: leveled ? [per, "level"] : per} : (leveled ? {per: "level"} : {}));
    const whole = set.count() === set.log().count(), base = set.log().firstRecordNumber();
    const at = (record) => (whole ? record - base : set.rank(record)) / total;
    const rows = [], programs = new Map();
    for (const r of t) {
        if (r.count < 3) continue;
        const row = {who: per ? r["col." + per] : null, level: leveled ? r["col.level"] : null, template: r.template,
            count: r.count, first: r.first, last: r.last, f0: at(r.first), f1: at(r.last)};
        // its own pace: the mean gap of its records, as a part of the set; every margin below is `pace` gaps
        row.margin = pace * (row.f1 - row.f0) / (row.count - 1);
        rows.push(row);
        const p = programs.get(row.who) || {f0: 1, f1: 0, first: r.first, last: r.last, rows: []};
        p.f0 = Math.min(p.f0, row.f0); p.f1 = Math.max(p.f1, row.f1); p.rows.push(row);
        p.first = Math.min(p.first, r.first); p.last = Math.max(p.last, r.last);
        programs.set(row.who, p);
    }
    // a template a word apart from another (a host, a name, a plural) is the same message again: it is no other
    // message of a phase, and rows of one program kin and starting (stopping) together are shown as one
    const words = (row) => row.words || (row.words = row.template.split(" "));
    const kin = (a, b) => {
        const x = words(a), y = words(b);
        if (x.length !== y.length) return false;
        let apart = 0;
        for (let i = 0; i < x.length && apart < 2; ++i) if (x[i] !== y[i]) ++apart;
        return apart < 2;
    };
    // how many other messages of its program start (stop) within its margin: many at once are a phase
    const alike = (row, end) => programs.get(row.who).rows
        .filter(x => x !== row && Math.abs(x[end] - row[end]) < row.margin && !kin(x, row)).length;
    const loud = (row) => !leveled || loudLevels.includes(row.level);
    // started: none long before it, then at its pace to the end of the set, its program writing before it
    const started = rows.filter(x => x.f0 > x.margin && 1 - x.f1 <= x.margin && programs.get(x.who).f0 < x.f0 - x.margin
        && loud(x)).map(x => ({...x, alike: alike(x, "f0"), score: -x.count * Math.log(1 - x.f0)}));
    // stopped: at its pace from the start of the set, then none far longer while its program goes on
    const stopped = rows.filter(x => x.f0 <= x.margin && 1 - x.f1 > x.margin && programs.get(x.who).f1 > x.f1 + x.margin)
        .map(x => ({...x, alike: alike(x, "f1"), score: -x.count * Math.log(Math.max(x.f1, 1e-9))}));
    const together = (list, end) => {
        const shown = [];
        for (const x of list.filter(x => x.alike <= 2).sort((a, b) => b.score - a.score)) {
            const same = shown.find(y => y.who === x.who && kin(x, y) && Math.abs(x[end] - y[end]) < Math.max(x.margin, y.margin));
            // the row counts the records of all its kin, from the first to the last of them: ten hosts that stop
            // answering are as many answers as they gave, not those of one host (redstart: count 9 of ~90 read
            // as a trifle)
            if (same) {
                same.similar = (same.similar || 0) + 1;
                same.count += x.count;
                same.first = Math.min(same.first, x.first);
                same.last = Math.max(same.last, x.last);
            } else shown.push({...x});
        }
        return shown;
    };
    const show = (list, end) => together(list, end).slice(0, top).map(x => {
        const out = {};
        if (per) out[per] = x.who;
        if (leveled) out.level = x.level;
        out.template = x.template;
        out.count = x.count;
        if (x.alike) out.alike = x.alike;
        if (x.similar) out.similar = x.similar;
        // the first and last records by their numbers, the template says what they are: twenty leads stay short
        out.first = x.first;
        out.last = x.last;
        // what makes it news: the program wrote long before a start, writes on long after a stop (redstart,
        // wheatear of mcp-eval: a stop with no such record was passed over as the background)
        if (end === "f0") out.programFirst = programs.get(x.who).first;
        else out.programLast = programs.get(x.who).last;
        return out;
    });
    return {started: show(started, "f0"), stopped: show(stopped, "f1")};
}

function changes(set, options) {
    const o = options || {};
    const per = o.per, parts = o.slices || 8, top = o.top || 10;
    const total = set.count();
    if (total === 0) return {records: 0, started: [], stopped: [], changed: [], silent: []};
    const size = Math.ceil(total / parts), n = Math.ceil(total / size);
    const rows = new Map(), tables = [], floor = [], kept = 4000;
    for (let k = 0; k < n; ++k) {
        const t = set.slice(k * size, (k + 1) * size).topMessages(kept, per ? {per: per} : {});
        tables.push(t);
        // a part keeps its `kept` most frequent messages: one not among them had at most as many as its last
        floor.push(t.count() < kept ? 0 : t.at(t.count() - 1).count);
        for (let i = 0; i < t.count(); ++i) {
            const r = t.at(i), who = per ? r["col." + per] : null;
            const key = who + "\u0001" + r.template;
            let row = rows.get(key);
            if (!row) rows.set(key, row = {who: who, template: r.template, counts: new Array(n).fill(0), at: []});
            row.counts[k] = r.count;
            row.at[k] = i;
        }
    }
    const changed = [];
    for (const row of rows.values()) {
        const c = row.counts, sum = c.reduce((a, b) => a + b, 0);
        if (sum < 3) continue;
        row.count = sum;
        const e = sum / n;
        let chi = 0;
        for (let k = 0; k < n; ++k) { const x = c[k] > 0 ? c[k] : floor[k] / 2; chi += (x - e) * (x - e) / e; }
        // even counts give a chi-square near n - 1; keep the ones far past it
        if (chi > 4 * n + 10) { row.score = chi; changed.push(row); }
    }
    // the messages of one program present in the same parts (a burst writes many) are one row: the most frequent,
    // with how many are alike
    const collapse = (list) => {
        const by = new Map();
        for (const row of list.sort((a, b) => b.score - a.score)) {
            const key = row.who + "\u0001" + row.counts.map(x => x > 0 ? 1 : 0).join("");
            const seen = by.get(key);
            if (seen) ++seen.alike; else { row.alike = 0; by.set(key, row); }
        }
        return [...by.values()];
    };
    const show = (list) => collapse(list).slice(0, top).map(row => {
        const k0 = row.counts.findIndex(x => x > 0), k1 = n - 1 - row.counts.slice().reverse().findIndex(x => x > 0);
        const first = tables[k0].at(row.at[k0]).records, last = tables[k1].at(row.at[k1]).records;
        const out = {};
        if (per) out[per] = row.who;
        out.template = row.template;
        out.count = row.count;
        out.byPart = row.counts.join(" ");
        if (row.alike) out.alike = row.alike;
        out.first = first.at(0);
        out.last = last.at(last.count() - 1);
        return out;
    });
    const {started, stopped} = startsAndStops(set, per, total, top);
    const silent = [], paused = [], restarted = [];
    if (per) {
        const end = set.lastTimeUtc(), begin = set.firstTimeUtc();
        if (end !== null && begin !== null) {
            const g = set.groupBy(per), span = end - begin;
            for (let i = 0; i < g.count(); ++i) {
                const r = g.at(i);
                if (r.count < 20) continue;
                const gap = end - r.records.lastTimeUtc();
                if (gap > span / 10) {
                    const row = {};
                    row[per] = r["col." + per];
                    row.count = r.count;
                    row.silentForMs = Math.round(gap);
                    row.last = r.records.at(r.count - 1);
                    silent.push(row);
                    continue;
                }
                // a pause: a program that writes often goes quiet far longer than its usual gap, then goes on
                if (r.count < 100) continue;
                const usual = span / r.count, gapMs = Math.max(20 * usual, 3000);
                const runs = r.records.gapRuns(gapMs);
                const m = runs.count();
                if (m < 2 || m > 6) continue;
                let longest = 0, after = null;
                for (let k = 1; k < m; ++k) {
                    const was = runs.at(k - 1), next = runs.at(k);
                    const gap = next.start - (+was.start + was.duration);
                    if (gap > longest) { longest = gap; after = next; }
                }
                const row = {};
                row[per] = r["col." + per];
                row.count = r.count;
                row.pausedForMs = Math.round(longest);
                row.usualGapMs = Math.round(usual);
                row.resumedAt = set.log().records(after.first, after.first + 1).at(0);
                paused.push(row);
            }
            // a restart: a program of more than one process (a column pid), in the order of their first records
            if (set.log().columns().some(c => c.id === "pid")) {
                const procs = set.groupBy([per, "pid"]), first = new Map();
                for (let i = 0; i < procs.count(); ++i) {
                    const r = procs.at(i), who = r["col." + per];
                    if (!first.has(who)) { first.set(who, r); continue; }
                    const row = {};
                    row[per] = who;
                    row.pid = r["col.pid"];
                    row.wasPid = first.get(who)["col.pid"];
                    row.lastOfOld = first.get(who).records.at(first.get(who).count - 1);
                    row.firstOfNew = r.records.at(0);
                    restarted.push(row);
                }
            }
            silent.sort((a, b) => b.silentForMs - a.silentForMs);
            paused.sort((a, b) => b.pausedForMs / b.usualGapMs - a.pausedForMs / a.usualGapMs);
        }
    }
    return {records: total, parts: n, started: started, stopped: stopped, changed: show(changed),
        silent: silent.slice(0, top), paused: paused.slice(0, top), restarted: restarted.slice(0, top)};
}
return changes;
})();
};

//! The forms of JS a model knows, given to the values of the engine (their prototypes the arguments), as a model
//! writes them: programs a model wrote with them failed and took it more turns (docs/experiments/
//! 2026-12-18-mcp-assist.md, runs 5 to 7; once only tables, tableAsArray). A table and a record set as arrays, over the rows of topMessages or groupBy, or the records of a
//! small set: for...of, [...t], map, filter, find, some, every, reduce, forEach, length, toArray(); rows of a table
//! too. A table reads every row (at), its fields as at() gives them; a set its records (toArray of the engine, a
//! small set only: no more than a table has rows, their values read at once and kept by each record), its length is
//! its count. A record keeps its values once read (r.values of the engine) and gives its row as an answer writes it
//! (r.row: record, values). A time has the methods of a string over its text (ISO, as an answer writes it:
//! t.slice(11, 19), t.includes("T")) and its length; its arithmetic stays (valueOf).
enum string familiarForms = q{
(function (table, set, record, time) {
    table.toArray = function () {
        const rows = [];
        for (let i = 0, n = this.count(); i < n; ++i) rows.push(this.at(i));
        return rows;
    };
    Object.defineProperty(table, "rows", {get() { return this.toArray(); }});
    const keep = (r, values) => Object.defineProperty(r, "values", {value: values});
    const readValues = Object.getOwnPropertyDescriptor(record, "values").get;
    Object.defineProperty(record, "values", {get() { const v = readValues.call(this); keep(this, v); return v; }});
    Object.defineProperty(record, "row", {get() { return {record: this.record, values: this.values}; }});
    const engineToArray = set.toArray;
    set.toArray = function () {
        const [records, values] = engineToArray.call(this);
        records.forEach((r, k) => keep(r, values[k]));
        return records;
    };
    for (const proto of [table, set]) {
        proto[Symbol.iterator] = function () { return this.toArray()[Symbol.iterator](); };
        for (const name of ["map", "filter", "find", "findIndex", "some", "every", "reduce", "forEach", "flatMap"])
            proto[name] = function (...args) { return this.toArray()[name](...args); };
        Object.defineProperty(proto, "length", {get() { return this.count(); }});
    }
    for (const name of ["slice", "substring", "substr", "split", "replace", "replaceAll", "includes", "startsWith",
            "endsWith", "indexOf", "match", "padStart", "padEnd", "localeCompare", "charAt", "at", "trim"])
        time[name] = function (...args) { return this.toString()[name](...args); };
    Object.defineProperty(time, "length", {get() { return this.toString().length; }});
})
};

version (unittest)
{
    // A logcat log of 2000 records over 20 s: Net and Disk write all along (two messages each, every other
    // record); from record 600 Net warns "request id=N timed out" every 100 records (14 in all); Disk's "answer
    // id=N done" is every 100 records up to record 700 (7) and never after, while Disk goes on; at record 1200
    // Gps starts a phase of 6 messages of its own, every 25 records each; Dns asks "query" every 100 records all
    // along and its replies of four hosts ("resolved hosta.net" ... "hostd.net", four templates a word apart, each
    // every 100 records) stop after record 700
    string newsLog()
    {
        import std.format : format;

        string text;
        foreach (i; 0 .. 2000)
        {
            const time = format!"11-03 14:22:%02d.%03d"(i / 100, (i % 100) * 10);
            string tag, level = "I", message;
            if (i >= 600 && i % 100 == 50)
                tag = "Net", level = "W", message = format!"request id=%d timed out"(i);
            else if (i <= 700 && i % 100 == 51)
                tag = "Disk", message = format!"answer id=%d done"(i);
            else if (i % 100 == 30)
                tag = "Dns", message = format!"query id=%d"(i);
            else if (i <= 700 && i % 100 >= 20 && i % 100 < 24)
                tag = "Dns", message = format!"resolved host%c.net id=%d"(cast(char)('a' + i % 100 - 20), i);
            else if (i >= 1200 && i % 25 < 6)
                tag = "Gps", message = format!"fix step %c id=%d"(cast(char)('a' + i % 25), i);
            else
                tag = i % 2 ? "Net" : "Disk", message = format!"%s id=%d"(i % 4 < 2 ? "poll" : "tick", i);
            text ~= format!"%s  1234  1250 %s %s: %s\n"(time, level, tag, message);
        }
        return text;
    }

    // A run of `code` over the log newsLog as log 1
    auto runOverNews(string code)
    {
        import core.time : seconds;
        import domain.document_id : DocumentId;
        import domain.index.test_store : storeOf, TestSource;
        import formats.logcat : LogcatFormat;
        import log_algebra.evaluation : TestEvaluation;
        import log_script.script_run : runScript, testHost;
        import log_script.script_stop : ScriptStop;

        auto t = TestEvaluation([DocumentId(1): storeOf(new TestSource(newsLog()),
            new LogcatFormat(LogcatFormat.Variant.Threadtime))]);
        return runScript(code, testHost(t.evaluation, new ScriptStop(10.seconds, null)));
    }
}

@("changes: a rare message a program starts while it goes on writing, and one it stops, are news; a phase is not")
unittest
{
    import log_script.script_run : numberOf;

    enum ch = `const ch = changes(openLogById(1).records(), {per: "tag"}); `;
    const where = (string kind, string word) => numberOf(runOverNews(ch ~ `return ch.` ~ kind
        ~ `.findIndex(r => r.template.includes("` ~ word ~ `"));`));
    assert(where("started", "timed out") == 0, "the warning that started");
    assert(where("stopped", "done") >= 0, "the answers that stopped");
    assert(numberOf(runOverNews(ch ~ `return ch.started.filter(r => r.tag === "Gps").length;`)) == 0,
        "a program that starts many messages at once is in a phase");
}

@("changes: a message started near the end of the set is judged by its own pace, not by the parts of the set")
unittest
{
    import log_script.script_run : numberOf;

    // over records [0, 950): the warning at 650, 750 and 850, the last fifth of the set
    assert(numberOf(runOverNews(`return changes(openLogById(1).records(0, 950), {per: "tag"}).started`
        ~ `.findIndex(r => r.template.includes("timed out"));`)) == 0);
}

@("changes: only changes is a name of the program, its helpers are not")
unittest
{
    import log_script.script_run : numberOf;

    assert(numberOf(runOverNews(`return typeof startsAndStops === "undefined" ? 1 : 0;`)) == 1);
}

@("changes: messages of a program a word apart (four hosts) stopping together are one message, shown once")
unittest
{
    import log_script.script_run : numberOf;

    enum ch = `const ch = changes(openLogById(1).records(), {per: "tag"}); const dns = ch.stopped.filter(r => r.tag === "Dns"); `;
    assert(numberOf(runOverNews(ch ~ `return dns.length;`)) == 1);
    assert(numberOf(runOverNews(ch ~ `return dns[0].similar;`)) == 3);
    assert(numberOf(runOverNews(ch ~ `return dns[0].count;`)) == 28, "the replies of all four hosts, 7 each");
    assert(numberOf(runOverNews(ch ~ `return dns[0].programLast - dns[0].last;`)) > 1000,
        "the program writes on long after: its queries go on to the end");
}
