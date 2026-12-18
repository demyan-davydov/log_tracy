//! The functions of JS every program has, written in JS over the calls of the record sets: run before the
//! program, in its context (an experiment of mcp-assist: what proves useful moves into the engine)
module log_script.script_library;

//! changes(set, {per, slices, top}): what changes in a set over its course, for a model looking for a fault in a
//! log whose steady messages are its background. The set is cut into `slices` parts of as many records each; a
//! message (a template of topMessages, apart for each value of the column `per`) is
//! - "started": none in the first two parts and more than two after;
//! - "stopped": more than two before and none in the last two parts;
//! - "changed": its count per part far from even (chi-square by part over the parts);
//! and a value of `per` is "silent" when its last record is long before the end of the set, "paused" when it
//! writes often and goes quiet far longer than its usual gap, then goes on, "restarted" when it has more than one
//! process (a column pid). Each row: kind,
//! the value of `per`, template, count, counts by part, its first and last record, how many messages of the program
//! are alike (in the same parts: a burst writes many, shown as one); the `top` strongest of each kind, strongest first.
enum string scriptLibrary = q{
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
    const started = [], stopped = [], changed = [];
    for (const row of rows.values()) {
        const c = row.counts, sum = c.reduce((a, b) => a + b, 0);
        if (sum < 3) continue;
        const firstPart = c.findIndex(x => x > 0), lastPart = n - 1 - c.slice().reverse().findIndex(x => x > 0);
        row.count = sum;
        // none in a part may be up to its floor: started or stopped only far above it
        const after = sum / (n - firstPart), before = sum / (lastPart + 1);
        const steady = (from, to) => c.slice(from, to + 1).every(x => x > 0);
        if (firstPart >= 2 && steady(firstPart, n - 1) && after > 3 * Math.max(floor[0], floor[1], 1)) { row.score = sum; started.push(row); continue; }
        if (lastPart <= n - 3 && steady(0, lastPart) && before > 3 * Math.max(floor[n - 1], floor[n - 2], 1)) { row.score = sum; stopped.push(row); continue; }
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
    return {records: total, parts: n, started: show(started), stopped: show(stopped), changed: show(changed),
        silent: silent.slice(0, top), paused: paused.slice(0, top), restarted: restarted.slice(0, top)};
}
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
