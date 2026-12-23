//! set.changes({per, top}) of a program: what changes in a set over its course (log_algebra/changes), as
//! a plain object of rows an answer writes: started, stopped, changed of the messages; silent, paused, restarted of
//! the apps (the values of `per`, under values of each row: row.values.app). Its record numbers are plain numbers
//! where twenty leads stay short (first, last, appFirst, appLast, at of changed; last of silent too, as first and last
//! of every row), records where a program reads on from them (resumedAt, lastOfOld, firstOfNew).
module log_script.script_changes;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.changes : Beside, Changes, ChangedRow, NewsRow, PausedRow, RestartedRow, SilentRow;
import log_algebra.core_error : badArgument;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.table : Cell, NoValue;
import log_script.script_api : force, guarded, JsRecords, optionsOf, plain, plainNull, position, ScriptRun, textOf;
import quickjs_ng;

package Value changesMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.changes : changes;
    import log_core.log_format : appColumnId;
    import log_script.script_kinds : columnIdsOf;

    return guarded(context, "changes", (ref ScriptRun run) {
        enum op = "changes", usage = `set.changes(): what started, stopped, changed of the messages `
            ~ `of each app (log.appColumn()); silent, paused, restarted of the apps; {per: ["ecu", "app"]}: apart for `
            ~ `each value of these columns, {per: null}: the whole log as one app; {top: 5}`;
        if (args.length > 1)
            throw badArgument(op, "it takes {per, top} alone", usage);
        // Of the log's own apps unless told: a model writes its first call before it knows the columns of the log, and
        // over the whole log as one app what one app began or ended is lost among the records of the rest
        // (docs/experiments/2026-12-22-record-number.md)
        const app = appColumnId(run.host.logs.outline(self.node.log.log, op).columns);
        immutable(string)[] per = app is null ? null : [app];
        size_t top = 5;
        if (args.length == 1)
        {
            optionsOf(args[0], "{per, top}", op, usage);
            auto columns = args[0]["per"];
            if (columns.isNull)
                per = null;
            else if (!columns.isUndefined)
                per = columnIdsOf(run, self, columns, /* canBeNone */ true, op, usage);
            auto most = args[0]["top"];
            if (!most.isUndefined)
                top = position(most, op, "top", usage);
            if (top == 0)
                throw badArgument(op, "top is 1 or more", usage);
        }
        const set = force(run, self.node, op);
        return written(context, run, changes(run.host.logs, set, per, top), per, set);
    });
}

//! The global changes(set, {per, top}), the call until 2026-12-22, refused with the method it became: like topMessages
//! and histogram it asks one set, and a model finds it in the text of RecordSet, which it reads anyway
//! (docs/experiments/2026-12-22-record-number.md)
package Value oldChangesFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "changes", (ref ScriptRun run) {
        throw badArgument("changes", "it is a method of a record set: set.changes(...)",
            `log.records().changes()`);
        return Value.init;
    });
}

private:

// The object of `found`, the values of `per` by their ids, the records of the log of `set`
Value written(ref Context context, ref ScriptRun run, const Caveated!Changes found, immutable(string)[] per,
    const Caveated!ComputedRecords set)
{
    import log_algebra.value : RecordRef;
    import log_script.script_kinds : JsRecord;
    import std.math : round;

    const c = found.value, caveats = found.caveats;
    const log = set.value.reading.log;
    const texts = textsBeside(run, c, set);
    Value number(double n) => plain(context, run, n, caveats);
    Value text(string s)
    {
        run.tally.caveats = run.tally.caveats.join(caveats);
        return context.make(s);
    }

    Value record(uint n) => run.classes.record.wrap(context, JsRecord(Caveated!RecordRef(RecordRef(log, n), caveats)));
    Value cell(ref const Cell v)
    {
        import log_algebra.computed_records : ComputedRecords;
        import std.sumtype : match;

        return v.match!((NoValue _) => plainNull(context, run, caveats), (long n) => number(n), (string s) => text(s),
            (ref const ComputedRecords _) => plainNull(context, run, caveats));
    }

    // a row with the values of `per` under values, as a record has them (row.values.app): beside its own fields, which
    // a column of the same id can't hide; no values without per, as a row of a table without columns
    Value item(const(Cell)[] who)
    {
        auto o = context.newObject();
        if (per.length == 0)
            return o;
        auto values = context.newObject();
        foreach (i, id; per)
            values[id] = cell(who[i]);
        o["values"] = values;
        return o;
    }

    Value array(alias one, R)(const(R)[] rows)
    {
        auto a = context.newArray();
        foreach (i, ref r; rows)
            a[i] = one(r);
        return a;
    }

    // the records of the app beside the change of a row, "<number> <text>" each; none of a row without them
    void nearby(ref Value o, ref const Beside beside)
    {
        import std.conv : to;

        if (beside.before.length + beside.after.length == 0)
            return;
        Value lines(const(uint)[] numbers)
        {
            auto a = context.newArray();
            foreach (i, n; numbers)
                a[i] = text(n.to!string ~ " " ~ texts.get(n, ""));
            return a;
        }

        auto both = context.newObject();
        both["before"] = lines(beside.before);
        both["after"] = lines(beside.after);
        o["nearby"] = both;
    }

    // a row of started or stopped, with the edge of its program that makes it news (`edge`, its record `program`)
    Value news(ref const NewsRow r, string edge, uint program)
    {
        auto o = item(r.who);
        if (r.level !is null)
            o["level"] = text(r.level);
        o["template"] = text(r.template_);
        o["count"] = number(r.count);
        if (r.alike)
            o["alike"] = number(r.alike);
        if (r.similar)
            o["similar"] = number(r.similar);
        // the first and last records by their numbers, the template says what they are: twenty leads stay short
        o["first"] = number(r.first);
        o["last"] = number(r.last);
        o[edge] = number(program);
        nearby(o, r.beside);
        return o;
    }

    auto o = context.newObject();
    // what it was kept apart by, given or not: the ids of the columns, none for the whole set as one app
    auto by = context.newArray();
    foreach (i, id; per)
        by[i] = context.make(id);
    o["per"] = by;
    o["count"] = number(c.records); // records until 2026-12-20: records is a set everywhere else
    o["started"] = array!((ref const NewsRow r) => news(r, "appFirst", r.appFirst))(c.started);
    o["stopped"] = array!((ref const NewsRow r) => news(r, "appLast", r.appLast))(c.stopped);
    o["changed"] = array!((ref const ChangedRow r) {
        auto row = item(r.who);
        row["template"] = text(r.template_);
        row["count"] = number(r.count);
        // where it departs most from its program: its records by `at`, as many as its program would give
        row["at"] = number(r.at);
        row["before"] = number(r.before);
        row["expected"] = number(round(r.expected));
        if (r.alike)
            row["alike"] = number(r.alike);
        if (r.echoes)
            row["echoes"] = number(r.echoes);
        row["first"] = number(r.first);
        row["last"] = number(r.last);
        nearby(row, r.beside);
        return row;
    })(c.changed);
    o["silent"] = array!((ref const SilentRow r) {
        auto row = item(r.who);
        row["count"] = number(r.count);
        row["silentForMs"] = number(round(r.silentForNs / 1e6));
        row["last"] = number(r.last); // a number, as last of every row (a record until 2026-12-20)
        return row;
    })(c.silent);
    o["paused"] = array!((ref const PausedRow r) {
        auto row = item(r.who);
        row["count"] = number(r.count);
        row["pausedForMs"] = number(round(r.pausedForNs / 1e6));
        row["usualGapMs"] = number(round(r.usualGapNs / 1e6));
        row["resumedAt"] = record(r.resumedAt);
        return row;
    })(c.paused);
    o["restarted"] = array!((ref const RestartedRow r) {
        auto row = item(r.who);
        row["pid"] = cell(r.pid);
        row["wasPid"] = cell(r.wasPid);
        row["lastOfOld"] = record(r.lastOfOld);
        row["firstOfNew"] = record(r.firstOfNew);
        return row;
    })(c.restarted);
    return o;
}

// The texts of the records beside the changes of `c` by their numbers, read at once, each cut to `besideChars`
string[uint] textsBeside(ref ScriptRun run, ref const Changes c, const Caveated!ComputedRecords set)
{
    import log_algebra.aggregates : materialize;
    import log_algebra.cells : columnOfField, recordNumberField;
    import log_algebra.numbers : RecordNumbers;
    import log_core.column_lookup : firstPayloadColumn;
    import std.algorithm.iteration : uniq;
    import std.algorithm.searching : countUntil;
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.sumtype : match;

    uint[] numbers;
    void add(ref const Beside b)
    {
        numbers ~= b.before;
        numbers ~= b.after;
    }

    foreach (ref r; c.started)
        add(r.beside);
    foreach (ref r; c.stopped)
        add(r.beside);
    foreach (ref r; c.changed)
        add(r.beside);
    if (numbers.length == 0)
        return null;
    const sorted = numbers.sort.uniq.array;
    const columns = run.host.logs.outline(set.value.reading.log.log, "changes").columns;
    const id = columns[firstPayloadColumn(columns)].id; // there is one: changes reads the templates of it
    const t = materialize(run.host.logs, Caveated!ComputedRecords(ComputedRecords(set.value.reading,
        RecordNumbers.of(sorted)), set.caveats), [id], 0, sorted.length);
    const numberAt = t.value.fields.countUntil!(f => f.name == recordNumberField);
    const textAt = t.value.fields.countUntil!(f => columnOfField(f.name) == id);
    string[uint] texts;
    foreach (row; 0 .. t.value.rowCount)
    {
        const number = t.value.cell(row, numberAt).match!((long x) => cast(uint) x, (ref const _) => uint.max);
        texts[number] = t.value.cell(row, textAt).match!((string s) => cutTo(s, besideChars), (ref const _) => "");
    }
    return texts;
}

// The characters of the text of a record beside a change: what it says, not a dump
enum size_t besideChars = 160;

// `text` of `most` characters at most, … at its end if it was cut
string cutTo(string text, size_t most)
{
    import std.conv : to;
    import std.range : take;
    import std.utf : byDchar;

    if (text.length <= most)
        return text;
    const cut = text.byDchar.take(most).to!string;
    return cut.length < text.length ? cut ~ "…" : text;
}

version (unittest)
{
    // A logcat log of 2000 records over 20 s: Net and Disk write all along (two messages each, every other
    // record); from record 1200 Net warns "request id=N timed out" every 20 records (40 in all); Disk's "answer
    // id=N done" is every 25 records up to record 700 (28) and never after, while Disk goes on; at record 1200
    // Gps starts a phase of 6 messages of its own, every 25 records each; Dns asks "query" every 10 records all
    // along and its replies of four hosts ("resolved hosta.net" ... "hostd.net", four templates a word apart, each
    // every 25 records, 28 each) stop after record 700: each past what chance gives so many records
    string newsLog()
    {
        import std.format : format;

        string text;
        foreach (i; 0 .. 2000)
        {
            const time = format!"11-03 14:22:%02d.%03d"(i / 100, (i % 100) * 10);
            string tag, level = "I", message;
            if (i >= 1200 && i % 20 == 10)
                tag = "Net", level = "W", message = format!"request id=%d timed out"(i);
            else if (i <= 700 && i % 25 == 10)
                tag = "Disk", message = format!"answer id=%d done"(i);
            else if (i <= 700 && i % 25 >= 20 && i % 25 < 24)
                tag = "Dns", message = format!"resolved host%c.net id=%d"(cast(char)('a' + i % 25 - 20), i);
            else if (i % 10 == 0)
                tag = "Dns", message = format!"query id=%d"(i);
            else if (i >= 1200 && i % 25 < 6)
                tag = "Gps", message = format!"fix step %c id=%d"(cast(char)('a' + i % 25), i);
            else
                tag = i % 2 ? "Net" : "Disk", message = format!"%s id=%d"(i % 4 < 2 ? "poll" : "tick", i);
            text ~= format!"%s  1234  1250 %s %s: %s\n"(time, level, tag, message);
        }
        return text;
    }

    // A log of a program Fan writing a tick and a load every 4 records, Disk the rest; in 800..999 Fan writes a
    // warning (an error from 900) every 2 records too
    string burstLog()
    {
        import std.format : format;

        string text;
        foreach (i; 0 .. 2000)
        {
            const time = format!"11-03 14:22:%02d.%03d"(i / 100, (i % 100) * 10);
            string tag = "Fan", level = "I", message;
            if (i % 4 == 0)
                message = format!"tick id=%d"(i);
            else if (i % 4 == 2)
                message = format!"load id=%d"(i);
            else if (i >= 800 && i < 1000)
                level = i < 900 ? "W" : "E", message = format!"rpm low id=%d"(i);
            else
                tag = "Disk", message = format!"poll id=%d"(i);
            text ~= format!"%s  1234  1250 %s %s: %s\n"(time, level, tag, message);
        }
        return text;
    }

    // A logcat log of 2000 records over 20 s, every 4th of a program each: Net all along; Cam none after record 400;
    // Wifi none in 800..1399; Audio of pid 1234, then of pid 5678 from record 1000
    string quietLog()
    {
        import std.format : format;

        string text;
        foreach (i; 0 .. 2000)
        {
            const time = format!"11-03 14:22:%02d.%03d"(i / 100, (i % 100) * 10);
            string tag = "Net";
            int pid = 1234;
            if (i % 4 == 1 && i < 400)
                tag = "Cam";
            else if (i % 4 == 2 && (i < 800 || i >= 1400))
                tag = "Wifi";
            else if (i % 4 == 3)
                tag = "Audio", pid = i < 1000 ? 1234 : 5678;
            text ~= format!"%s %5d  1250 I %s: poll id=%d\n"(time, pid, tag, i);
        }
        return text;
    }

    // A run of `code` over the logcat log `log` (newsLog by default), of the variant its detector tells, as log 1
    auto runOverNews(string code, string log = newsLog())
    {
        import core.time : seconds;
        import domain.document_id : DocumentId;
        import domain.index.test_store : storeOf, TestSource;
        import formats.logcat : LogcatDetector;
        import log_algebra.evaluation : TestEvaluation;
        import log_script.script_run : runScript, testHost;
        import log_script.script_stop : ScriptStop;

        auto detector = new LogcatDetector();
        const head = cast(const(ubyte)[]) log;
        auto t = TestEvaluation([DocumentId(1): storeOf(new TestSource(log),
            detector.create(detector.detect("x.log", head).variant, head))]);
        return runScript(code, testHost(t.evaluation, new ScriptStop(10.seconds, null)));
    }
}

@("changes: a log whose lines have a year is read by time as one without")
unittest
{
    import log_script.script_run : numberOf;
    import std.array : replace;

    enum r = `const r = openLogById(1).records(); `;
    const log = quietLog(), withYear = log.replace("11-03 14:22", "2026-11-03 14:22");
    foreach (what; [`r.changes({per: "tag"}).silent.length`, `r.changes({per: "tag"}).paused.length`,
        `r.changes({per: "tag"}).restarted.length`])
    {
        const expected = numberOf(runOverNews(r ~ `return ` ~ what ~ `;`, log));
        assert(expected > 0, what ~ ": something to tell");
        assert(numberOf(runOverNews(r ~ `return ` ~ what ~ `;`, withYear)) == expected, what);
    }
}

@("changes: a rare message a program starts while it goes on writing, and one it stops, are news; a phase is not")
unittest
{
    import log_script.script_run : numberOf;

    enum ch = `const ch = openLogById(1).records().changes({per: "tag"}); `;
    const where = (string kind, string word) => numberOf(runOverNews(ch ~ `return ch.` ~ kind
        ~ `.findIndex(r => r.template.includes("` ~ word ~ `"));`));
    assert(where("started", "timed out") == 0, "the warning that started");
    assert(where("stopped", "done") >= 0, "the answers that stopped");
    assert(numberOf(runOverNews(ch ~ `return ch.started.filter(r => r.values.tag === "Gps").length;`)) == 0,
        "a program that starts many messages at once is in a phase");
}

@("changes: a message started near the end of the set is judged by its own pace, not by the parts of the set")
unittest
{
    import log_script.script_run : numberOf;

    // over records [0, 1400): the warning from 1210, the last seventh of the set
    assert(numberOf(runOverNews(`return openLogById(1).records(0, 1400).changes({per: "tag"}).started`
        ~ `.findIndex(r => r.template.includes("timed out"));`)) == 0);
}

@("changes: a method of a set; its options wrong, and the call it was until 2026-12-22, are errors of changes")
unittest
{
    import log_script.script_run : numberOf;

    enum set = `openLogById(1).records()`;
    foreach (call; [set ~ `.changes(5)`, set ~ `.changes({top: 0})`, set ~ `.changes({per: ["tag", "tag"]})`,
        set ~ `.changes({per: "nope"})`, set ~ `.changes({}, 1)`, `changes(` ~ set ~ `, {per: "tag"})`, `changes()`])
        assert(numberOf(runOverNews(`try { ` ~ call ~ `; } catch (e) { return e.where === "changes" && e.hint ? 1 : 0; }`
            ~ ` return 2;`)) == 1, call);
    assert(numberOf(runOverNews(`try { changes(` ~ set ~ `); } catch (e) { return e.message.includes("set.changes(") ? 1 : 0; }`))
        == 1, "the old call says the new one");
}

@("changes: over a log, a program silent before the end, one paused, one of a new pid, by per and the pid")
unittest
{
    import log_script.script_run : numberOf;

    enum ch = `const ch = openLogById(1).records().changes({per: "tag"}); `;
    assert(numberOf(runOverNews(ch ~ `const s = ch.silent; return s.length === 1 && s[0].values.tag === "Cam" && typeof s[0].last === "number" ? 1 : 0;`,
        quietLog())) == 1);
    assert(numberOf(runOverNews(ch ~ `return ch.paused.length === 1 && ch.paused[0].values.tag === "Wifi" `
        ~ `&& ch.paused[0].resumedAt.number === 1402 ? 1 : 0;`, quietLog())) == 1);
    assert(numberOf(runOverNews(ch ~ `const r = ch.restarted; return r.length === 1 && r[0].values.tag === "Audio" `
        ~ `&& r[0].wasPid === 1234 && r[0].pid === 5678 && r[0].firstOfNew.number === 1003 ? 1 : 0;`, quietLog())) == 1);
}

@("changes: messages of a program a word apart (four hosts) stopping together are one message, shown once")
unittest
{
    import log_script.script_run : numberOf;

    enum ch = `const ch = openLogById(1).records().changes({per: "tag"}); const dns = ch.stopped.filter(r => r.values.tag === "Dns"); `;
    assert(numberOf(runOverNews(ch ~ `return dns.length;`)) == 1);
    assert(numberOf(runOverNews(ch ~ `return dns[0].similar;`)) == 3);
    assert(numberOf(runOverNews(ch ~ `return dns[0].template.split(" ").filter(w => w === "*").length;`)) == 1,
        "the host they differ in is *: the row is of them all, not of one");
    assert(numberOf(runOverNews(ch ~ `return ch.stopped.concat(ch.started).some(r => !r.similar && r.template.includes("*")) ? 1 : 0;`))
        == 0, "a message alone keeps its words");
    assert(numberOf(runOverNews(ch ~ `return dns[0].count;`)) == 112, "the replies of all four hosts, 28 each");
    assert(numberOf(runOverNews(ch ~ `return dns[0].appLast - dns[0].last;`)) > 1000,
        "the program writes on long after: its queries go on to the end");
}

@("changes: a burst is changed against its program, where and by how much, a template of two levels one row")
unittest
{
    import log_script.script_run : numberOf;

    enum row = `const r = openLogById(1).records().changes({per: "tag"}).changed.find(r => r.template.includes("rpm low")); `;
    assert(numberOf(runOverNews(row ~ `return r.values.tag === "Fan" && r.count === 100 && r.level === undefined `
        ~ `&& r.at >= 800 && r.at < 1000 && r.before > r.expected && Number.isInteger(r.expected) ? 1 : 0;`,
        burstLog())) == 1);
}

@("changes: per null, the whole set is one program: a burst is changed, no program is silent or restarted")
unittest
{
    import log_script.script_run : numberOf;

    enum ch = `const ch = openLogById(1).records().changes({per: null}); `;
    assert(numberOf(runOverNews(ch ~ `return ch.changed.some(r => r.template.includes("rpm low")) ? 1 : 0;`,
        burstLog())) == 1);
    // of a log where by tag one is silent, one paused and one restarted
    assert(numberOf(runOverNews(ch ~ `return ch.silent.length + ch.paused.length + ch.restarted.length;`,
        quietLog())) == 0);
    assert(numberOf(runOverNews(ch ~ `return ch.count;`, burstLog())) == 2000);
    assert(numberOf(runOverNews(ch ~ `return [...ch.started, ...ch.stopped, ...ch.changed].some(r => "values" in r) ? 0 : 1;`,
        burstLog())) == 1, "no per: no values");
    assert(numberOf(runOverNews(ch ~ `return ch.per.length;`, burstLog())) == 0);
}

@("changes: by default apart for each app of the log, the column log.appColumn() names, told in per")
unittest
{
    import log_script.script_run : numberOf;

    enum same = `const r = openLogById(1).records(), given = r.changes({per: "tag"}); `
        ~ `const all = c => JSON.stringify([c.per, c.started, c.stopped, c.changed, c.silent, c.paused, c.restarted]); `
        ~ `const alike = (a, b) => all(a) === all(b); `;
    foreach (log; [newsLog(), quietLog()])
        foreach (call; [`r.changes()`, `r.changes({top: 10})`, `r.changes({per: openLogById(1).appColumn()})`])
            assert(numberOf(runOverNews(same ~ `return given.per.join() === "tag" && alike(` ~ call ~ `, given) ? 1 : 0;`,
                log)) == 1, call);
}

@("changes: the strongest rows show the records of their app beside the change, up to it and after it")
unittest
{
    import log_script.script_run : numberOf;

    enum ch = `const ch = openLogById(1).records().changes(); `;
    // the replies of Dns stop, its queries go on
    enum dns = ch ~ `const r = ch.stopped.find(r => r.values.tag === "Dns"), {before, after} = r.nearby; `;
    assert(numberOf(runOverNews(dns ~ `return before.at(-1).startsWith(r.last + " resolved") ? 1 : 0;`)) == 1,
        "the last of the message ends those before");
    assert(numberOf(runOverNews(dns ~ `return after.length > 1 && after.every(t => / query id=/.test(t)) ? 1 : 0;`)) == 1,
        "its app alone after, with no more of the message");
    // the warning of Net starts
    assert(numberOf(runOverNews(ch ~ `const r = ch.started.find(r => r.template.includes("timed out")); `
        ~ `return r.nearby.after[0].startsWith(r.first + " request") && r.nearby.before.every(t => / (poll|tick) id=/.test(t)) ? 1 : 0;`))
        == 1, "the first of the message begins those after");
    // where a burst departs
    assert(numberOf(runOverNews(ch ~ `const r = ch.changed.find(r => r.template.includes("rpm low")); `
        ~ `return parseInt(r.nearby.before.at(-1)) <= r.at && parseInt(r.nearby.after[0]) > r.at ? 1 : 0;`, burstLog())) == 1);
}

@("changes: of a log without times (logcat brief), all but silent and paused, which are of times")
unittest
{
    import log_script.script_run : numberOf;
    import std.format : format;

    string log;
    foreach (i; 0 .. 400)
    {
        const pid = i < 300 ? 1234 : 5678;
        log ~= i > 300 && i % 3 == 0 ? format!"W/Net( %s): request %s timed out\n"(pid, i) : format!"I/Net( %s): poll %s\n"(pid, i);
    }
    foreach (what; [`c.started[0].template.includes("timed out")`, `c.restarted[0].firstOfNew.number === 300`,
            `c.silent.length + c.paused.length === 0`])
        assert(numberOf(runOverNews(`const c = openLogById(1).records().changes(); return ` ~ what ~ ` ? 1 : 0;`, log)) == 1,
            what);
}

@("changes: apart for each level, given as a column of per: the level named once")
unittest
{
    import log_script.script_run : numberOf;

    foreach (per; [`"level"`, `["level", "tag"]`, `["tag", "level"]`])
        assert(numberOf(runOverNews(`const c = openLogById(1).records().changes({per: ` ~ per ~ `});
            const news = c.started.concat(c.stopped);
            return news.length > 0 && news.every(r => r.level === r.values.level) ? 1 : 0;`)) == 1, per);
}
