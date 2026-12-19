//! changes(set, {per, slices, top}) of a program: what changes in a set over its course (log_algebra/changes), as
//! a plain object of rows an answer writes: started, stopped, changed of the messages; silent, paused, restarted of
//! the programs (the values of `per`). Its record numbers are plain numbers where twenty leads stay short (first,
//! last, programFirst, programLast), records where a program reads on from them (last of silent, resumedAt,
//! lastOfOld, firstOfNew).
module log_script.script_changes;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.changes : Changes, ChangedRow, NewsRow, PausedRow, RestartedRow, SilentRow;
import log_algebra.core_error : badArgument;
import log_algebra.log_ref : LogRef;
import log_algebra.table : Cell, NoValue;
import log_script.script_api : force, guarded, optionsOf, plain, plainNull, position, ScriptRun, textOf;
import quickjs_ng;

package Value changesFunction(Context context, Value, scope Value[] args)
{
    import log_algebra.changes : changes;
    import log_script.script_kinds : columnsOf;

    return guarded(context, "changes", (ref ScriptRun run) {
        enum op = "changes", usage = `changes(investigation.log.records(), {per: "app"}): what started, stopped, `
            ~ `changed of the messages of each app; silent, paused, restarted of the apps; {slices: 8, top: 10}`;
        if (args.length < 1 || args.length > 2)
            throw badArgument(op, "it takes a record set and may take {per, slices, top}", usage);
        auto given = run.classes.records.tryUnwrap(args[0]);
        if (given.isNull)
            throw badArgument(op, "it takes a record set first", usage);
        auto self = given.get;
        immutable(string)[] per;
        size_t parts = 8, top = 10;
        if (args.length == 2)
        {
            optionsOf(args[1], "{per, slices, top}", op, usage);
            auto columns = args[1]["per"];
            if (columns.isString)
                per = [textOf(run, columns, op)];
            else if (!columns.isUndefined)
                per = columnsOf(run, self, columns, /* canBeNone */ true, op, usage);
            auto slices = args[1]["slices"];
            if (!slices.isUndefined)
                parts = position(slices, op, "slices", usage);
            auto most = args[1]["top"];
            if (!most.isUndefined)
                top = position(most, op, "top", usage);
            if (parts == 0 || top == 0)
                throw badArgument(op, "slices and top are 1 or more", usage);
        }
        const set = force(run, self.node, op);
        return written(context, run, changes(run.host.logs, set, per, parts, top), per, set.value.reading.log);
    });
}

private:

// The object of `found`, the values of `per` by their ids, the records of `log`
Value written(ref Context context, ref ScriptRun run, const Caveated!Changes found, immutable(string)[] per,
    LogRef log)
{
    import log_algebra.value : RecordRef;
    import log_script.script_kinds : JsRecord;
    import std.conv : to;
    import std.math : round;

    const c = found.value, caveats = found.caveats;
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

    Value item(const(Cell)[] who)
    {
        auto o = context.newObject();
        foreach (i, id; per)
            o[id] = cell(who[i]);
        return o;
    }

    Value array(alias one, R)(const(R)[] rows)
    {
        auto a = context.newArray();
        foreach (i, ref r; rows)
            a[i] = one(r);
        return a;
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
        return o;
    }

    auto o = context.newObject();
    o["records"] = number(c.records);
    o["parts"] = number(c.parts);
    o["started"] = array!((ref const NewsRow r) => news(r, "programFirst", r.programFirst))(c.started);
    o["stopped"] = array!((ref const NewsRow r) => news(r, "programLast", r.programLast))(c.stopped);
    o["changed"] = array!((ref const ChangedRow r) {
        auto row = item(r.who);
        row["template"] = text(r.template_);
        row["count"] = number(r.count);
        string parts;
        foreach (k, x; r.byPart)
            parts ~= (k ? " " : "") ~ x.to!string;
        row["byPart"] = text(parts);
        if (r.alike)
            row["alike"] = number(r.alike);
        row["first"] = number(r.first);
        row["last"] = number(r.last);
        return row;
    })(c.changed);
    o["silent"] = array!((ref const SilentRow r) {
        auto row = item(r.who);
        row["count"] = number(r.count);
        row["silentForMs"] = number(round(r.silentForNs / 1e6));
        row["last"] = record(r.last);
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

@("changes: a global of every program; a first argument not a set and slices of 0 are errors of changes")
unittest
{
    import log_script.script_run : numberOf;

    assert(numberOf(runOverNews(`return typeof changes === "function" ? 1 : 0;`)) == 1);
    foreach (call; [`changes(5)`, `changes(openLogById(1).records(), {slices: 0})`])
        assert(numberOf(runOverNews(`try { ` ~ call ~ `; } catch (e) { return e.where === "changes" && e.hint ? 1 : 0; }`
            ~ ` return 2;`)) == 1, call);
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
