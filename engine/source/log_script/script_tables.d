//! The aggregates of a record set of a program, each a table: groupBy and distinct by a key,
//! topMessages, extract, histogram; and the methods of a table: count, at (a row as an object of
//! JS, the first and the last record of its set too), sortBy, slice; the methods of an array (log_script.script_library).
//! Their calls go through the adapter of script_api (guarded) like the others.
module log_script.script_tables;

import log_algebra.core_error : badArgument;
import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.grouping : Grouping;
import log_algebra.table : Cell, CellType, NoValue, Table;
import log_algebra.record_node : RecordNode;
import log_algebra.value : RecordRef;
import log_script.script_api : force, clockNow, makeRoom, valueRoom, flagOf, guarded, JsRecords, optionsOf, plain, plainNull, position, regexOfValue, ScriptRun,
    textOf;
import log_script.script_kinds : bootNsOf, cellValue, columnIdsOf, keyOf, regexKeyOf, JsMoment, JsRecord, JsTable, momentOf, nsOf, table, tableOfRows,
    withinTableRows;
import quickjs_ng;

package Value groupByMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : groupBy;

    return grouped!groupBy(context, self, args, "groupBy", `set.groupBy("app"): a row a value of the column app, `
        ~ `its count and its records; set.groupBy(["ecu", "app"]); set.groupBy(re("user=(\\w+)"), 1)`);
}

package Value distinctMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : distinct;

    return grouped!distinct(context, self, args, "distinct", `set.distinct("app"): a row a value of the column app `
        ~ `and its count; set.distinct(["ecu", "app"]); set.distinct(re("user=(\\w+)"), 1)`);
}

// The table of the groups of `self` by the aggregate `aggregate` of the engine
private Value grouped(alias aggregate)(ref Context context, ref JsRecords self, scope Value[] args, string op,
    string usage)
{
    return guarded(context, op, (ref ScriptRun run) {
        const grouping = groupingOf(context, run, self, args, op, usage);
        return table(context, run, aggregate(run.host.logs, force(run, self.node, op), grouping));
    });
}

package Value topMessagesMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : topMessages, TopPage;

    return guarded(context, "topMessages", (ref ScriptRun run) {
        enum op = "topMessages", usage = `set.topMessages(10): the 10 most frequent messages, numbers, hex and base64 left out `
            ~ `(retry # of #), with the values put back (filled) and the # of many values (varying); {least: true}: `
            ~ `the least frequent; {per: "app"} or {per: ["ecu", "app"]}: counted apart for each app, 10 rows in all; `
            ~ `{from: 100}: from the 101st, t.total messages in all`;
        if (args.length < 1 || args.length > 2)
            throw badArgument(op, "it takes a count and may take {per, least, from}", usage);
        const n = position(args[0], op, "a count", usage);
        immutable(string)[] per;
        bool least;
        // The rows within what a pass may build and the values of the program may hold, so that a page too big comes
        // short, not refused: its total says so
        auto page = TopPage(0);
        if (args.length == 2)
        {
            optionsOf(args[1], "{per, least, from}", op, usage);
            auto columns = args[1]["per"];
            per = columnIdsOf(run, self, columns, /* canBeNone */ true, op, usage);
            least = flagOf(args[1], "least", op, usage);
            auto from = args[1]["from"];
            if (!from.isUndefined)
                page.from = position(from, op, "a rank from 0", usage);
        }
        const set = force(run, self.node, op);
        const room = valueRoom(run);
        page.budget = room < run.limits.passBytes ? room : run.limits.passBytes;
        auto found = topMessages(run.host.logs, set, n, per, least, page, run.host.ranks);
        makeRoom(run, found.value.bytes, self.node); // the room it was sized by counts the sets kept for asking again
        return table(context, run, found);
    });
}

package Value extractMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : extract;

    return guarded(context, "extract", (ref ScriptRun run) {
        enum op = "extract", usage = `set.extract(re("took (\\d+) ms"), 1): a row a record it is found in, the `
            ~ `record and the value of the group; {column: "payload"}: in a column, not the text of the record`;
        if (args.length < 2 || args.length > 3)
            throw badArgument(op, "it takes a regular expression and its group", usage);
        auto re = regexOfValue(run, args[0], op);
        if (re.isNull)
            throw badArgument(op, "it takes a regular expression and its group", usage);
        auto column = args.length == 3 ? optionsOf(args[2], "{column}", op, usage)["column"] : context.undefined;
        const key = regexKeyOf(run, re.get, args[1], column, op, usage);
        const set = force(run, self.node, op);
        withinTableRows(run, set, op);
        return table(context, run, extract(run.host.logs, set, key));
    });
}

package Value histogramMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : firstTime, histogram;
    import log_algebra.table : Table;
    import log_algebra.value : Elapsed, Moment;
    import log_core.log_message : TimeKind;

    return guarded(context, "histogram", (ref ScriptRun run) {
        enum op = "histogram", usage = "set.histogram(60000): how many records a minute, from the first record of the "
            ~ "set; {origin: 0}: steps from midnight UTC (of a log of a time since boot: from boot), or from a time";
        if (args.length < 1 || args.length > 2 || !args[0].isNumber)
            throw badArgument(op, "it takes a step of milliseconds and may take {origin}", usage);
        const stepNs = nsOf(args[0].to!double, op, usage);
        const clock = clockNow(run, self.node.log);
        const set = force(run, self.node, op);
        Caveated!Moment origin;
        bool given;
        if (args.length == 2)
        {
            optionsOf(args[1], "{origin}", op, usage);
            auto from = args[1]["origin"];
            if (!from.isUndefined)
            {
                given = true;
                origin = clock.reading == TimeKind.SinceBoot // milliseconds since boot, its own time
                    ? Caveated!Moment(Moment(clock.onAxis(bootNsOf(from, op, usage))), Caveats.init)
                    : momentOf(run, from, op, usage);
            }
        }
        if (!given)
        {
            const first = firstTime(run.host.logs, set, op);
            if (!first.value.isNull)
                origin = Caveated!Moment(first.value.get, Caveats.init);
        }
        auto counts = histogram(run.host.logs, set, Elapsed(stepNs), origin.value);
        return table(context, run, Caveated!Table(counts.value, counts.caveats.join(origin.caveats)));
    });
}

package Value tableSliceMethod(Context context, ref JsTable self, scope Value[] args)
{
    import log_algebra.aggregates : slice;

    return guarded(context, "slice", (ref ScriptRun run) {
        import log_script.script_api : sliceEnds;

        enum usage = "table.slice(20, 40): the rows from position 20 to 39; table.slice(-10): the last 10";
        const window = sliceEnds(args, usage).within(self.table.value.rowCount);
        return tableOfRows(context, run, slice(self.table, window.from, window.to));
    });
}

package Value tableCountMethod(Context context, ref JsTable self, scope Value[] args)
{
    return guarded(context, "count", (ref ScriptRun run) {
        if (args.length)
            throw badArgument("count", "it takes no arguments", "table.count()");
        return plain(context, run, cast(double) self.table.value.rowCount, self.table.caveats);
    });
}

package Value tableTotalProperty(Context context, ref JsTable self)
{
    return guarded(context, "total", (ref ScriptRun run) => plain(context, run, cast(double) self.table.value.total,
        self.table.caveats));
}

package Value tableAtMethod(Context context, ref JsTable self, scope Value[] args)
{
    return guarded(context, "at", (ref ScriptRun run) {
        import log_script.script_api : atIndex, atPosition;

        enum usage = `table.at(0): the first row of the table, an object of its fields: row.values.app, row.count; `
            ~ `table.at(-1): the last`;
        if (args.length != 1)
            throw badArgument("at", "it takes a position", usage);
        const t = self.table;
        const index = atIndex(atPosition(args[0], usage), t.value.rowCount);
        if (index.isNull)
            return plainNull(context, run, t.caveats);
        auto row = rowValue(context, run, t, index.get);
        addEnds(context, run, row, t, index.get);
        return row;
    });
}

// Row `k` of `t` as the program reads it: the fields of the row by their names, the values of its columns under
// values (row.values.app), as a record has them
private Value rowValue(ref Context context, ref ScriptRun run, const Caveated!Table t, size_t k)
{
    import log_algebra.cells : columnOfField;

    auto row = context.newObject();
    Value values; // made at the first column: a table of none (histogram) has no values
    foreach (i, ref field; t.value.fields)
    {
        auto value = cellValue(context, run, t.value.cell(k, i), field.type, t.caveats);
        if (const column = columnOfField(field.name))
        {
            if (!values.isValid)
                values = context.newObject();
            values[column] = value;
        }
        else
            row[field.name] = value;
    }
    if (values.isValid)
        row["values"] = values;
    return row;
}

// The numbers of the first and the last record of the set of row `k` of `t` as `first` and `last` of `row`, as a
// model reads a row (row.records.first for row.first); none for a table without a field of sets or an empty set
private void addEnds(ref Context context, ref ScriptRun run, ref Value row, const Caveated!Table t, size_t k)
{
    import log_algebra.computed_records : ComputedRecords;
    import std.algorithm.searching : countUntil;
    import std.sumtype : match;

    const i = t.value.fields.countUntil!(f => f.type == CellType.records);
    if (i < 0)
        return;
    t.value.cell(k, i).match!((ref const ComputedRecords set) {
        if (set.numbers.empty)
            return;
        row["first"] = plain(context, run, set.numbers.at(0), t.caveats);
        row["last"] = plain(context, run, set.numbers.at(set.numbers.length - 1), t.caveats);
    }, (_) {});
}

package Value sortByMethod(Context context, ref JsTable self, scope Value[] args)
{
    import log_algebra.aggregates : sortBy;

    return guarded(context, "sortBy", (ref ScriptRun run) {
        enum op = "sortBy", usage = `table.sortBy("count", {descending: true}): the rows by the field count, `
            ~ "the largest first; a cell of no value last";
        if (args.length < 1 || args.length > 2 || !args[0].isString)
            throw badArgument(op, "it takes the name of a field and may take {descending}", usage);
        const field = textOf(run, args[0], op);
        bool descending;
        if (args.length == 2)
        {
            optionsOf(args[1], "{descending}", op, usage);
            descending = flagOf(args[1], "descending", op, usage);
        }
        return tableOfRows(context, run, sortBy(self.table, field, descending));
    });
}

// The key of a grouping of the arguments: a column, an array of columns, or a regular expression,
// its group (a number or a name) and {column} (keyOf, shared with blocks and gapRuns)
private Grouping groupingOf(ref Context context, ref ScriptRun run, ref JsRecords self, scope Value[] args, string op,
    string usage)
{
    if (args.length < 1 || args.length > 3)
        throw badArgument(op, "it takes a column, an array of columns, or a regular expression and its group", usage);
    auto column = args.length == 3 ? optionsOf(args[2], "{column}", op, usage)["column"] : context.undefined;
    return Grouping.byKey(keyOf(run, self, args[0], args.length >= 2 ? args[1] : context.undefined, column, op,
        usage));
}

version (unittest)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.table : Table;
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_limits : ScriptLimits;
    import log_script.script_run;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.sumtype : match;

    // The names of the fields of `t`
    string[] fieldsOf(const Table t)
    {
        string[] names;
        foreach (ref f; t.fields)
            names ~= f.name;
        return names;
    }

    // The cells of the row `row` of `t` as text: a set as its numbers, no value as "-"
    string[] rowOf(const Table t, size_t row)
    {
        string[] cells;
        foreach (ref cell; t.row(row))
            cells ~= cell.match!((NoValue _) => "-", (long n) => n.to!string, (string s) => s,
                (ref const ComputedRecords set) => set.numbers.array.to!string);
        return cells;
    }

    // The error of `code` is a wrong argument of the call `op`, with a hint of how to call it
    void refusedWithHint(string code, string op)
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == op && error.hint.canFind(op ~ "("),
            code ~ ": " ~ error.where ~ ": " ~ error.message ~ " | " ~ error.hint);
    }
}

@("a column given as col(id) wherever an id of a column is taken: groupBy, distinct, per, select, column")
unittest
{
    enum same = `const r = openLogById(1).records();
        const eq = (a, b) => JSON.stringify(a.rows) === JSON.stringify(b.rows);
        const changed = per => { const c = r.changes({per}); return JSON.stringify([c.count, c.per, c.started, c.stopped, c.changed]); };
        return eq(r.groupBy(col("tag")), r.groupBy("tag")) && eq(r.groupBy([col("tag"), "level"]), r.groupBy(["tag", "level"]))
            && eq(r.distinct(col("tag")), r.distinct("tag"))
            && eq(r.topMessages(3, {per: col("tag")}), r.topMessages(3, {per: "tag"}))
            && eq(r.topMessages(3, {per: [col("tag")]}), r.topMessages(3, {per: ["tag"]}))
            && eq(r.select([col("tag")]), r.select(["tag"]))
            && eq(r.extract(re("^(.)"), 1, {column: col("tag")}), r.extract(re("^(.)"), 1, {column: "tag"}))
            && changed(col("tid")) === changed("tid") ? 1 : 0;`;
    assert(numberOf(run(same)) == 1);
}

@("groupBy: a row a value of a column, by its first record: the value, count, records")
unittest
{
    const t = tableOf(run(`return openLogById(1).records().groupBy("tag");`));
    assert(fieldsOf(t) == ["values.tag", "count", "records"]);
    assert(t.rowCount == 2 && rowOf(t, 0) == ["Net", "2", "[0, 1]"] && rowOf(t, 1) == ["Disk", "2", "[2, 3]"]);
    const of = tableOf(run(`return openLogById(1).records().where(col("level").between("error", "warn")).groupBy("tag");`));
    assert(of.rowCount == 2 && rowOf(of, 0) == ["Net", "1", "[1]"] && rowOf(of, 1) == ["Disk", "1", "[2]"], "of a set");
}

@("groupBy: a row a combination of the values of columns")
unittest
{
    const t = tableOf(run(`return openLogById(1).records().groupBy(["tag", "tid"]);`));
    assert(fieldsOf(t) == ["values.tag", "values.tid", "count", "records"]);
    assert(t.rowCount == 2 && rowOf(t, 0) == ["Net", "1250", "2", "[0, 1]"], rowOf(t, 0).to!string);
}

@("groupBy: a row a value a regular expression extracts, by its group; the records without it last")
unittest
{
    const t = tableOf(run(`return openLogById(1).records().groupBy(re("id=(\\d+)"), 1);`));
    assert(fieldsOf(t) == ["value", "count", "records"]);
    assert(t.rowCount == 3 && rowOf(t, 0) == ["42", "1", "[0]"] && rowOf(t, 1) == ["7", "1", "[2]"]
        && rowOf(t, 2) == ["-", "2", "[1, 3]"]);
    const named = tableOf(run(`return openLogById(1).records().groupBy(re("id=(?<n>\\d+)"), "n");`));
    assert(named.rowCount == 3 && rowOf(named, 0) == ["42", "1", "[0]"], "a group by its name");
    const column = tableOf(run(`return openLogById(1).records().groupBy(re("^(.)"), 1, {column: "tag"});`));
    assert(column.rowCount == 2 && rowOf(column, 0) == ["N", "2", "[0, 1]"], "in a column");
}

@("distinct: the rows of groupBy without their records")
unittest
{
    const t = tableOf(run(`return openLogById(1).records().distinct("tag");`));
    assert(fieldsOf(t) == ["values.tag", "count"] && t.rowCount == 2 && rowOf(t, 1) == ["Disk", "2"]);
    const extracted = tableOf(run(`return openLogById(1).records().distinct(re("id=(\\d+)"), 1);`));
    assert(fieldsOf(extracted) == ["value", "count"] && extracted.rowCount == 3);
}

@("grouped: the caveats of the set kept with the table")
unittest
{
    foreach (op; ["groupBy", "distinct"])
    {
        const trimmed = run(`return openLogById(2).records().` ~ op ~ `("id");`);
        assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1, op);
    }
}

@("grouped: a table past the memory of values stops the program")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 256;
    const error = errorOf(run(`return openLogById(1).records().groupBy("payload");`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("groupingOf: a column, columns, or a regular expression with its group and options")
unittest
{
    foreach (op; ["groupBy", "distinct"])
    {
        foreach (args; [``, `1`, `[]`, `["tag", 1]`, `"tag", 1`, `re("(a)")`, `re("(a)"), 1.5`, `re("(a)"), 1, 2`,
                `re("(a)"), 1, {column: 5}`, `re("(a)"), 1, {}, 3`, `text(re("a"))`,
                `["a","b","c","d","e","f","g","h","i","j"]`])
            refusedWithHint("return openLogById(1).records()." ~ op ~ "(" ~ args ~ ");", op);
        foreach (args; [`"nope"`, `["tag", "tag"]`, `re("(a)"), 2`, `re("(a)"), "nope"`, `re("(a)"), 1, {column: "nope"}`])
        {
            const code = "return openLogById(1).records()." ~ op ~ "(" ~ args ~ ");";
            const error = errorOf(run(code));
            assert(error.kind == ScriptErrorKind.badArgument && error.where == op, code ~ ": " ~ error.where);
        }
    }
}

@("topMessages: the most frequent templates of the texts, the least with least, apart for each sender by per")
unittest
{
    const t = tableOf(run(`return openLogById(1).records().topMessages(2);`));
    assert(fieldsOf(t) == ["template", "count", "records", "filled", "varying"]);
    assert(t.rowCount == 2 && rowOf(t, 0) == ["connected id=#", "1", "[0]", "connected id=42", ""]
        && rowOf(t, 1) == ["retry # of #", "1", "[1]", "retry 3 of 5", ""], "a tie by the first record; values put back");
    const least = tableOf(run(`return openLogById(1).records().topMessages(1, {least: true});`));
    assert(least.rowCount == 1 && rowOf(least, 0)[0] == "connected id=#");
    const per = tableOf(run(`return openLogById(1).records().topMessages(9, {per: ["tag"]});`));
    assert(fieldsOf(per) == ["template", "values.tag", "count", "records", "filled", "varying"] && per.rowCount == 4
        && rowOf(per, 2) == ["failed id=#", "Disk", "1", "[2]", "failed id=7", ""]);
    const one = tableOf(run(`return openLogById(1).records().topMessages(9, {per: "tag"});`));
    assert(fieldsOf(one) == fieldsOf(per) && one.rowCount == 4 && rowOf(one, 2) == rowOf(per, 2), "a column as a string");
}

@("topMessages: a page of the list from {from}, the messages of the set in all as total; a table of no page its rows")
unittest
{
    enum top = `const all = openLogById(1).records().topMessages(9), page = openLogById(1).records().topMessages(1, {from: 1});`;
    assert(numberOf(run(top ~ `return all.count() > 2 && all.total === all.count() ? 1 : 0;`)) == 1, "all of them");
    assert(numberOf(run(top ~ `return page.count() === 1 && page.total === all.count()
        && page.at(0).template === all.at(1).template ? 1 : 0;`)) == 1, "the second message, of all");
    assert(numberOf(run(top ~ `return openLogById(1).records().topMessages(2, {from: 9}).total === all.count() ? 1 : 0;`))
        == 1, "past the last: the total all the same");
    assert(numberOf(run(`return openLogById(1).records().groupBy("tag").total;`)) == 2, "no page: its rows");
}

@("topMessages: the ranking of a set kept by the host (ScriptHost.ranks) for the pages of the program and the next one")
unittest
{
    import core.time : seconds;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.message_ranks : MessageRankings;
    import log_script.script_stop : ScriptStop;

    auto ranks = new MessageRankings(1 << 20);
    ScriptOutcome runKept(string code)
    {
        auto stop = new ScriptStop(10.seconds);
        auto t = TestEvaluation(testStores(), () => stop.requested, &stop.grown);
        auto host = testHost(t.evaluation, stop);
        host.ranks = ranks;
        return runScript(code, host, ScriptLimits.init);
    }

    enum pages = `const set = openLogById(1).records(); let names = [];
        for (let from = 0; ; ) { const t = set.topMessages(1, {from}); for (let i = 0; i < t.count(); ++i) names.push(t.at(i).template);
            from += t.count(); if (from >= t.total) break; }
        const all = set.topMessages(9); let whole = [];
        for (let i = 0; i < all.count(); ++i) whole.push(all.at(i).template);
        return names.length > 1 && names.join("|") === whole.join("|") ? 1 : 0;`;
    assert(numberOf(runKept(pages)) == 1 && ranks.length == 1, "the pages one by one as the whole list; one ranking");
    assert(numberOf(runKept(pages)) == 1 && ranks.length == 1, "the next program by the same ranking");
    runKept(`return openLogById(1).records().topMessages(1, {least: true});`);
    assert(ranks.length == 2, "another order: a ranking of its own");
}

@("topMessages: a page within the memory left to the values of the program: shorter, not a fault of memory")
unittest
{
    // From too little memory for anything to enough for the whole list: some limit gives a shorter page
    bool shorter;
    for (size_t most = 256; most < 64 << 10 && !shorter; most += 64)
    {
        ScriptLimits limits;
        limits.valueBytes = most;
        const outcome = run(`const t = openLogById(1).records().topMessages(9); return t.count() < t.total ? 1 : 0;`,
            limits);
        shorter = outcome.ok && numberOf(outcome) == 1;
    }
    assert(shorter, "a page cut to the memory left, not refused");
}

@("topMessages: sets kept for asking again give way to a page, they are no fault of memory")
unittest
{
    import core.time : seconds;
    import domain.document_id : DocumentId;
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_script.script_stop : ScriptStop;

    ScriptLimits limits;
    // Four counts keep some 59,000 bytes for asking again, the program holds some 6,000 more; the room left is some
    // 30,000, with the counts some 89,000: the page is sized to that, and its first message alone, 8,571 records,
    // holds some 35,000
    limits.valueBytes = 95_000;
    // the records decoded by the program, `then` run after its page
    size_t decoded(string then)
    {
        auto t = TestEvaluation([DocumentId(1): storeOf(10_000)]);
        const outcome = runScript(`const all = openLogById(1).records();
            const sets = ["[0-4]", "[5-9]", "[0-2]", "[3-6]"].map(ends => all.where(text(re(ends + "$"))));
            for (const s of sets) s.count();
            const rows = all.topMessages(9).count();` ~ then ~ ` return rows;`,
            testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits)), limits);
        assert(outcome.ok, "the counts held the room of the page: " ~ outcome.error.message);
        assert(numberOf(outcome) >= 1);
        return *t.decodes;
    }

    const once = decoded("");
    // The premise, not the result: memory is so short that a set counted is given away and read anew
    assert(decoded(` for (const s of sets) s.count();`) > once, "a set counted was given away: no pressure otherwise");
}

@("a row of topMessages and of groupBy has first and last: the numbers of the first and last records of its set")
unittest
{
    // a guard: addEnds gave them before; the description names them since 2026-12-20 (docs/stories/top-messages-pages.md)
    enum ends = `const ok = (row) => row.first === row.records.at(0).number && row.last === row.records.at(-1).number;
        const r = openLogById(1).records();
        return ok(r.topMessages(1).at(0)) && ok(r.groupBy("tag").at(0)) && ok(r.groupBy(re("(\\w+)"), 1).at(0)) ? 1 : 0;`;
    assert(numberOf(run(ends)) == 1);
}

@("topMessages: a count from 1, options per, least and from only")
unittest
{
    foreach (args; [``, `"2"`, `-1`, `1.5`, `2, 3`, `2, {per: 1}`, `2, {per: [1]}`, `2, {least: 1}`, `2, {}, 3`,
            `2, {from: -1}`, `2, {from: "1"}`])
        refusedWithHint("return openLogById(1).records().topMessages(" ~ args ~ ");", "topMessages");
    foreach (args; [`0`, `2, {per: ["nope"]}`, `2, {per: ["tag", "tag"]}`])
    {
        const error = errorOf(run("return openLogById(1).records().topMessages(" ~ args ~ ");"));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "topMessages", args ~ ": " ~ error.where);
    }
}

@("extract: a row a record a group of a regular expression is found in: the record, the value")
unittest
{
    const t = tableOf(run(`return openLogById(1).records().extract(re("id=(\\d+)"), 1);`));
    assert(fieldsOf(t) == ["number", "value"] && t.rowCount == 2 && rowOf(t, 0) == ["0", "42"] && rowOf(t, 1) == ["2", "7"]);
    const named = tableOf(run(`return openLogById(1).records().extract(re("id=(?<n>\\d+)"), "n");`));
    assert(named.rowCount == 2 && rowOf(named, 1) == ["2", "7"]);
    const column = tableOf(run(`return openLogById(1).records().extract(re("^(.)"), 1, {column: "tag"});`));
    assert(column.rowCount == 4 && rowOf(column, 3) == ["3", "D"]);
}

@("extract: a set past the rows of a table is refused before the scan")
unittest
{
    ScriptLimits limits;
    limits.tableRows = 3;
    const error = errorOf(run(`return openLogById(1).records().extract(re("(a)"), 1);`, limits));
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "extract" && error.hint.canFind(".slice("),
        error.message ~ " | " ~ error.hint);
    assert(tableOf(run(`return openLogById(1).records().slice(0, 3).extract(re("(i)"), 1);`, limits)).rowCount == 2);
}

@("extract: a regular expression, its group and {column}")
unittest
{
    foreach (args; [``, `"tag"`, `re("(a)")`, `re("(a)"), 1.5`, `re("(a)"), 1, 2`, `re("(a)"), 1, {column: 5}`,
            `re("(a)"), 1, {}, 3`])
        refusedWithHint("return openLogById(1).records().extract(" ~ args ~ ");", "extract");
}

version (unittest)
{
    import log_script.script_api : logcatTime;
}

@("histogram: the records a step of time from the first record of the set, or from an origin")
unittest
{
    enum t = `const t = +openLogById(1).records().firstTimeUtc();`; // 120 ms of the test log
    const fromFirst = tableOf(run(`return openLogById(1).records().histogram(3);`));
    assert(fieldsOf(fromFirst) == ["time", "count"] && fromFirst.rowCount == 2);
    assert(rowOf(fromFirst, 0) == [logcatTime(120).to!string, "3"] && rowOf(fromFirst, 1) == [logcatTime(123).to!string, "1"]);
    foreach (origin; [`t + 1`, `new Date(t + 1)`, `openLogById(1).records().slice(1, 2).firstTimeUtc()`])
    {
        const from = tableOf(run(t ~ `return openLogById(1).records().histogram(3, {origin: ` ~ origin ~ `});`));
        assert(from.rowCount == 2 && rowOf(from, 0) == [logcatTime(118).to!string, "1"]
            && rowOf(from, 1) == [logcatTime(121).to!string, "3"], origin);
    }
    assert(tableOf(run(`return openLogById(1).records().slice(0, 0).histogram(3);`)).rowCount == 0, "an empty set");
}

@("histogram: of a log of a time since boot, steps of milliseconds since boot")
unittest
{
    const fromFirst = tableOf(run(`return openLogById(3).records().histogram(1000);`));
    assert(fromFirst.rowCount == 1 && rowOf(fromFirst, 0) == ["1500000000", "2"]);
    const fromZero = tableOf(run(`return openLogById(3).records().histogram(1000, {origin: 0});`));
    assert(fromZero.rowCount == 2 && rowOf(fromZero, 0) == ["1000000000", "1"] && rowOf(fromZero, 1) == ["2000000000", "1"]);
}

@("histogram: the caveats of the set kept")
unittest
{
    const trimmed = run(`return openLogById(2).records().histogram(1000);`);
    assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1);
}

@("histogram: a step of milliseconds above 0, an origin of the time of the log")
unittest
{
    foreach (args; [``, `"1"`, `NaN`, `1, 2`, `1, {origin: "x"}`, `1, {}, 3`, `1, {origin: openLogById(1).records().at(0)}`])
        refusedWithHint("return openLogById(1).records().histogram(" ~ args ~ ");", "histogram");
    foreach (args; [`1000, {origin: openLogById(1).records().firstTimeUtc()}`, `1000, {origin: new Date(0)}`])
        refusedWithHint("return openLogById(3).records().histogram(" ~ args ~ ");", "histogram");
    foreach (args; [`0`, `-1`])
    {
        const error = errorOf(run("return openLogById(1).records().histogram(" ~ args ~ ");"));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "histogram", args ~ ": " ~ error.where);
    }
}

@("table.slice: its rows by position, fewer at its end")
unittest
{
    const table = tableOf(run(`return openLogById(1).records().select(["tag"]).slice(2, 7);`));
    assert(table.rowCount == 2 && table.cell(0, 0).match!((long n) => n == 2, _ => false));
    assert(tableOf(run(`return openLogById(1).records().select(["tag"]).slice(9, 10);`)).rowCount == 0);
    assert(errorOf(run(`return openLogById(1).records().select(["tag"]).slice("a", 1);`)).where == "slice");
}

@("table.count: how many rows a table has")
unittest
{
    assert(numberOf(run(`return openLogById(1).records().groupBy("tag").count();`)) == 2);
    assert(numberOf(run(`return openLogById(1).records().slice(0, 0).select().count();`)) == 0);
    assert(errorOf(run(`return openLogById(1).records().groupBy("tag").count(1);`)).where == "count");
}

@("table.at: a row as an object of its fields: numbers, texts, times, null, record sets")
unittest
{
    enum tags = `const t = openLogById(1).records().groupBy("tag");`;
    assert(numberOf(run(tags ~ `const g = t.at(0); return g.values.tag === "Net" && g.count === 2 ? 1 : 0;`)) == 1);
    assert(recordsOf(run(tags ~ `return t.at(1).records;`)) == [2, 3], "a set of the group");
    assert(recordsOf(run(tags ~ `return t.at(1).records.firstWhere(text(re("id")));`)) == [2], "a set like any other");
    assert(isNone(run(tags ~ `return t.at(2);`)), "null past the end");
    assert(recordsOf(run(tags ~ `return t.at(-1).records;`)) == [2, 3] && isNone(run(tags ~ `return t.at(-3);`)),
        "below 0 from the end");
    assert(numberOf(run(`const t = openLogById(1).records().groupBy(re("id=(\\d+)"), 1); return t.at(2).value === null ? 1 : 0;`)) == 1,
        "null of no value");
    assert(numberOf(run(`const r = openLogById(1).records().select(["time"]).at(1);
        return r.number === 1 && +r.values.time === +openLogById(1).records().slice(1, 2).firstTimeUtc() ? 1 : 0;`)) == 1, "a time");
    assert(fractionOf(run(`return openLogById(3).records().histogram(1000).at(0).time;`)) == 1500, "a time since boot: milliseconds");
    assert(numberOf(run(tags ~ `let n = 0; for (let i = 0; i < t.count(); ++i) n += t.at(i).records.count();
        return n;`)) == 4, "the groups walked through");
}

@("table.at: the caveats of the table go with its values")
unittest
{
    const number = run(`const n = openLogById(2).records().groupBy("id").at(0).count; return n;`);
    assert(numberOf(number) == 2 && number.value.caveats.trimmed.length == 1, "records 2 and 3 of one id");
    const set = run(`return openLogById(2).records().groupBy("id").at(0).records;`);
    assert(set.ok && set.value.caveats.trimmed.length == 1);
}

@("table.at: a whole position, one")
unittest
{
    foreach (args; [``, `"0"`, `1.5`, `0, 1`])
        refusedWithHint(`return openLogById(1).records().groupBy("tag").at(` ~ args ~ `);`, "at");
}

@("table: its rows as an array a model writes: for...of, spread, map, filter, find, some, reduce, rows, length")
unittest
{
    enum tags = `const t = openLogById(1).records().groupBy("tag");`;
    assert(numberOf(run(tags ~ `let n = 0; for (const g of t) n += g.count; return n;`)) == 4, "for...of");
    assert(numberOf(run(tags ~ `return [...t].length;`)) == 2, "spread");
    assert(numberOf(run(tags ~ `return t.map(g => g.count).join() === "2,2" ? 1 : 0;`)) == 1);
    assert(numberOf(run(tags ~ `return t.filter(g => g.values.tag === "Disk").length;`)) == 1);
    assert(numberOf(run(tags ~ `return t.find(g => g.values.tag === "Disk").count;`)) == 2);
    assert(numberOf(run(tags ~ `return t.some(g => g.count > 1) && t.every(g => g.count === 2) ? 1 : 0;`)) == 1);
    assert(numberOf(run(tags ~ `return t.reduce((n, g) => n + g.count, 0);`)) == 4);
    assert(numberOf(run(tags ~ `let n = 0; t.forEach(g => n += g.count); return n;`)) == 4);
    assert(numberOf(run(tags ~ `return t.rows.length + t.length + t.toArray().length;`)) == 6, "rows, length, toArray");
    assert(recordsOf(run(tags ~ `return t.rows[1].records;`)) == [2, 3], "a row as at() gives it");
}

@("table.rows: built once and kept on the table, so a loop over t.rows[i] reads the table once; toArray() a copy each time")
unittest
{
    enum tags = `const t = openLogById(1).records().groupBy("tag");`;
    assert(numberOf(run(tags ~ `return t.rows === t.rows ? 1 : 0;`)) == 1, "kept");
    assert(numberOf(run(tags ~ `return t.toArray() !== t.toArray() && t.toArray() !== t.rows ? 1 : 0;`)) == 1,
        "toArray: a copy each time");
    assert(numberOf(run(tags ~ `return t.slice(0).rows !== t.rows ? 1 : 0;`)) == 1, "of each table its own");
    assert(numberOf(run(tags ~ `t.rows = []; return t.rows.length;`)) == 2, "not replaced by an assignment");
    // a change of the array stays in it, as of a field; the table itself, its for...of and at() keep its order
    assert(numberOf(run(tags ~ `t.rows.reverse(); return t.rows[0].values.tag === [...t][1].values.tag`
        ~ ` && t.at(0).values.tag === [...t][0].values.tag ? 1 : 0;`)) == 1, "sorted kept, the table as it was");
    assert(numberOf(run(tags ~ `Object.freeze(t); return t.rows.length;`)) == 2, "of a frozen table read, not kept");
    assert(numberOf(run(`const r = openLogById(1).records().at(0); Object.freeze(r); return Object.keys(r.values).length;`)) > 0,
        "a frozen record's values read, not kept");
}

@("table.at: a row of record sets tells the first and the last record of its set as numbers, as a model reads them")
unittest
{
    enum tags = `const t = openLogById(1).records().groupBy("tag");`;
    assert(numberOf(run(tags ~ `const g = t.at(1); return g.first * 10 + g.last;`)) == 23);
    assert(numberOf(run(`const r = openLogById(1).records().topMessages(1).at(0); return r.first <= r.last ? 1 : 0;`)) == 1);
    assert(numberOf(run(`const r = openLogById(1).records().select(["tag"]).at(0); return "first" in r ? 0 : 1;`)) == 1,
        "a table without sets: none");
}

@("table.sortBy: the rows of a table by a field, ascending or descending, stable; no value last")
unittest
{
    enum ids = `const t = openLogById(1).records().groupBy(re("id=(\\d+)"), 1);`; // 42, 7, none
    const down = tableOf(run(ids ~ `return t.sortBy("count", {descending: true});`));
    assert(rowOf(down, 0) == ["-", "2", "[1, 3]"] && rowOf(down, 1)[0] == "42" && rowOf(down, 2)[0] == "7");
    const up = tableOf(run(ids ~ `return t.sortBy("value");`));
    assert(rowOf(up, 0)[0] == "42" && rowOf(up, 1)[0] == "7" && rowOf(up, 2)[0] == "-");
    assert(tableOf(run(ids ~ `return t.sortBy("value", {descending: true});`)).rowOf(0)[0] == "7");
    // a column by its path in the row: row.values.tag
    assert(numberOf(run(`return openLogById(1).records().groupBy("tag").sortBy("values.tag").at(0).values.tag === "Disk" ? 1 : 0;`))
        == 1);
}

@("table.sortBy: a field of values, {descending}")
unittest
{
    foreach (args; [``, `1`, `"count", 1`, `"count", {descending: 1}`, `"count", {}, 2`])
        refusedWithHint(`return openLogById(1).records().groupBy("tag").sortBy(` ~ args ~ `);`, "sortBy");
    foreach (args; [`"nope"`, `"records"`])
    {
        const error = errorOf(run(`return openLogById(1).records().groupBy("tag").sortBy(` ~ args ~ `);`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "sortBy", args ~ ": " ~ error.where);
    }
}

@("table.at: the sets of its cells are counted with the table, not again for each row read")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 4096;
    const walked = run(`const t = openLogById(1).records().groupBy("tag");
        for (let k = 0; k < 10000; ++k) t.at(k % 2).records; return 1;`, limits);
    assert(walked.ok, walked.error.message);
}

@("table.sortBy: with table.slice, only its new array of rows counted: the cells are shared")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 4096;
    const sorted = run(`const t = openLogById(1).records().groupBy("tag"); for (let k = 0; k < 50; ++k) t.sortBy("count"); return 1;`,
        limits);
    assert(sorted.ok, sorted.error.message);
    const sliced = run(`const t = openLogById(1).records().groupBy("tag"); for (let k = 0; k < 50; ++k) t.slice(0, 2); return 1;`,
        limits);
    assert(sliced.ok, sliced.error.message);
}
