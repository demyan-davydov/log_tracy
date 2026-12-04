//! The aggregates of a record set of a program, each a table: groupBy and distinct by a key,
//! topMessages, extract, histogram; and the methods of a table: count, at (a row as an object of
//! JS), sortBy, slice.
//! Their calls go through the adapter of script_api (guarded) like the others.
module log_script.script_tables;

import log_algebra.core_error : badArgument;
import log_algebra.caveats : Caveated, Caveats;
import log_algebra.grouping : Grouping;
import log_algebra.table : Cell, CellType, NoValue;
import log_script.script_api : clockNow, guarded, JsRecords, plain, plainNull, position, ScriptRun, textOf;
import log_script.script_kinds : bootNsOf, columnsOf, JsMoment, JsTable, momentOf, nsOf, table, tableOfRows,
    withinTableRows;
import utils.portable_regex : PortableRegex;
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
        const grouping = groupingOf(run, self, args, op, usage);
        return table(context, run, aggregate(run.logs, self.set, grouping));
    });
}

package Value topMessagesMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : topMessages;

    return guarded(context, "topMessages", (ref ScriptRun run) {
        enum op = "topMessages", usage = `set.topMessages(10): the 10 most frequent messages, numbers left out `
            ~ `(retry # of #); {least: true}: the least frequent; {per: "app"} or {per: ["ecu", "app"]}: counted apart `
            ~ `for each app, 10 rows in all`;
        if (args.length < 1 || args.length > 2)
            throw badArgument(op, "it takes a count and may take {per, least}", usage);
        const n = position(args[0], op, "a count", usage);
        immutable(string)[] per;
        bool least;
        if (args.length == 2)
        {
            if (!args[1].isObject)
                throw badArgument(op, "the options are an object: {per, least}", usage);
            auto columns = args[1]["per"];
            if (columns.isString)
                per = [textOf(run, columns, op)];
            else if (!columns.isUndefined)
                per = columnsOf(run, self, columns, true, op, usage);
            auto isLeast = args[1]["least"];
            if (!isLeast.isUndefined)
            {
                if (!isLeast.isBool)
                    throw badArgument(op, "least is true or false", usage);
                least = isLeast.to!bool;
            }
        }
        return table(context, run, topMessages(run.logs, self.set, n, per, least));
    });
}

package Value extractMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : extract;

    return guarded(context, "extract", (ref ScriptRun run) {
        enum op = "extract", usage = `set.extract(re("took (\\d+) ms"), 1): a row a record it is found in, the `
            ~ `record and the value of the group; {column: "payload"}: in a column, not the text of the record`;
        auto key = extractKeyOf(run, args, op, usage);
        if (key.isNull)
            throw badArgument(op, "it takes a regular expression and its group", usage);
        withinTableRows(run, self.set, op);
        with (key.get)
            return table(context, run, name.length ? extract(run.logs, self.set, re, name, column)
                : extract(run.logs, self.set, re, number, column));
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
        const clock = clockNow(run, self.set);
        Caveated!Moment origin;
        bool given;
        if (args.length == 2)
        {
            if (!args[1].isObject)
                throw badArgument(op, "the options are an object: {origin}", usage);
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
            const first = firstTime(run.logs, self.set);
            if (!first.value.isNull)
                origin = Caveated!Moment(first.value.get, Caveats.init);
        }
        auto counts = histogram(run.logs, self.set, Elapsed(stepNs), origin.value);
        return table(context, run, Caveated!Table(counts.value, counts.caveats.join(origin.caveats)));
    });
}

package Value tableSliceMethod(Context context, ref JsTable self, scope Value[] args)
{
    import log_algebra.aggregates : slice;

    return guarded(context, "slice", (ref ScriptRun run) {
        enum usage = "table.slice(20, 20): the rows from position 20, 20 of them";
        if (args.length != 2)
            throw badArgument("slice", "it takes an offset and a limit", usage);
        return tableOfRows(context, run, slice(self.table, position(args[0], "slice", "an offset", usage),
            position(args[1], "slice", "a limit", usage)));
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

package Value tableAtMethod(Context context, ref JsTable self, scope Value[] args)
{
    return guarded(context, "at", (ref ScriptRun run) {
        enum usage = `table.at(0): the first row of the table, an object of its fields: row["col.app"], row.count`;
        if (args.length != 1)
            throw badArgument("at", "it takes a position", usage);
        const k = position(args[0], "at", "a position", usage);
        const t = self.table;
        if (k >= t.value.rowCount)
            return plainNull(context, run, t.caveats);
        auto row = context.newObject();
        foreach (i, ref field; t.value.fields)
            row[field.name] = cellValue(context, run, t.value.cell(k, i), field.type, t.caveats);
        return row;
    });
}

// A cell of a table of the caveats `caveats` as a value of the program: a number, a string, a time,
// a record set, null; a time since boot (a duration) in milliseconds
private Value cellValue(ref Context context, ref ScriptRun run, ref const Cell cell, CellType type,
    const Caveats caveats)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.spans : SpanSet;
    import log_algebra.value : milliseconds, Moment;
    import std.sumtype : match;

    return cell.match!((NoValue _) => plainNull(context, run, caveats), (long n) {
        final switch (type)
        {
        case CellType.time:
            return run.classes.moment.wrap(context, JsMoment(Caveated!Moment(Moment(n), caveats)));
        case CellType.duration:
            return plain(context, run, milliseconds(n), caveats);
        case CellType.integer:
        case CellType.text:
        case CellType.records:
        case CellType.spans:
            return plain(context, run, cast(double) n, caveats);
        }
    }, (string text) {
        run.tally.caveats = run.tally.caveats.join(caveats);
        return context.make(text);
    }, (ref const ComputedRecords set) => run.classes.records.wrap(context, // counted with the table
        JsRecords(Caveated!ComputedRecords(set, caveats))),
        (ref const SpanSet _) => spansUnread());
}

private Value spansUnread()
{
    throw badArgument("at", "a cell of spans can't be read yet");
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
            if (!args[1].isObject)
                throw badArgument(op, "the options are an object: {descending}", usage);
            auto given = args[1]["descending"];
            if (!given.isUndefined)
            {
                if (!given.isBool)
                    throw badArgument(op, "descending is true or false", usage);
                descending = given.to!bool;
            }
        }
        return tableOfRows(context, run, sortBy(self.table, field, descending));
    });
}

// What a value is extracted by: a regular expression, its group by number or by name, the column
// (none: the text of the record)
private struct ExtractKey
{
    PortableRegex re;
    size_t number;
    string name;
    string column;
}

// The key of extract of the arguments: a regular expression, its group and {column}; null if the
// first is no regular expression
private auto extractKeyOf(ref ScriptRun run, scope Value[] args, string op, string usage)
{
    import std.typecons : Nullable;

    Nullable!ExtractKey key;
    if (args.length < 2 || args.length > 3)
        return key;
    auto found = run.classes.regex.tryUnwrap(args[0]);
    if (found.isNull)
        return key;
    ExtractKey k;
    k.re = found.get.regex;
    if (args.length == 3)
    {
        if (!args[2].isObject)
            throw badArgument(op, "the options are an object: {column}", usage);
        auto given = args[2]["column"];
        if (!given.isUndefined)
        {
            if (!given.isString)
                throw badArgument(op, "the column is the id of a column, a string", usage);
            k.column = textOf(run, given, op);
        }
    }
    if (args[1].isString)
        k.name = textOf(run, args[1], op);
    else
        k.number = position(args[1], op, "a group", usage);
    key = k;
    return key;
}

// The key of a grouping of the arguments: a column, an array of columns, or a regular expression,
// its group (a number or a name) and {column}
private Grouping groupingOf(ref ScriptRun run, ref JsRecords self, scope Value[] args, string op, string usage)
{
    if (args.length == 1 && args[0].isString)
        return Grouping.byColumns([textOf(run, args[0], op)]);
    if (args.length == 1 && args[0].isArray)
        return Grouping.byColumns(columnsOf(run, self, args[0], false, op, usage));
    auto key = extractKeyOf(run, args, op, usage);
    if (!key.isNull)
        with (key.get)
            return name.length ? Grouping.byExtract(re, name, column) : Grouping.byExtract(re, number, column);
    throw badArgument(op, "it takes a column, an array of columns, or a regular expression and its group", usage);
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
                (ref const ComputedRecords set) => set.numbers.array.to!string, _ => "?");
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

@("groupBy: a row a value of a column, by its first record: the value, count, records")
unittest
{
    const t = tableOf(run(`return logs(1).groupBy("tag");`));
    assert(fieldsOf(t) == ["col.tag", "count", "records"]);
    assert(t.rowCount == 2 && rowOf(t, 0) == ["Net", "2", "[0, 1]"] && rowOf(t, 1) == ["Disk", "2", "[2, 3]"]);
    const of = tableOf(run(`return logs(1).where(col("level").range("error", "warn")).groupBy("tag");`));
    assert(of.rowCount == 2 && rowOf(of, 0) == ["Net", "1", "[1]"] && rowOf(of, 1) == ["Disk", "1", "[2]"], "of a set");
}

@("groupBy: a row a combination of the values of columns")
unittest
{
    const t = tableOf(run(`return logs(1).groupBy(["tag", "tid"]);`));
    assert(fieldsOf(t) == ["col.tag", "col.tid", "count", "records"]);
    assert(t.rowCount == 2 && rowOf(t, 0) == ["Net", "1250", "2", "[0, 1]"], rowOf(t, 0).to!string);
}

@("groupBy: a row a value a regular expression extracts, by its group; the records without it last")
unittest
{
    const t = tableOf(run(`return logs(1).groupBy(re("id=(\\d+)"), 1);`));
    assert(fieldsOf(t) == ["value", "count", "records"]);
    assert(t.rowCount == 3 && rowOf(t, 0) == ["42", "1", "[0]"] && rowOf(t, 1) == ["7", "1", "[2]"]
        && rowOf(t, 2) == ["-", "2", "[1, 3]"]);
    const named = tableOf(run(`return logs(1).groupBy(re("id=(?<n>\\d+)"), "n");`));
    assert(named.rowCount == 3 && rowOf(named, 0) == ["42", "1", "[0]"], "a group by its name");
    const column = tableOf(run(`return logs(1).groupBy(re("^(.)"), 1, {column: "tag"});`));
    assert(column.rowCount == 2 && rowOf(column, 0) == ["N", "2", "[0, 1]"], "in a column");
}

@("distinct: the rows of groupBy without their records")
unittest
{
    const t = tableOf(run(`return logs(1).distinct("tag");`));
    assert(fieldsOf(t) == ["col.tag", "count"] && t.rowCount == 2 && rowOf(t, 1) == ["Disk", "2"]);
    const extracted = tableOf(run(`return logs(1).distinct(re("id=(\\d+)"), 1);`));
    assert(fieldsOf(extracted) == ["value", "count"] && extracted.rowCount == 3);
}

@("grouped: the caveats of the set kept with the table")
unittest
{
    foreach (op; ["groupBy", "distinct"])
    {
        const trimmed = run(`return logs(2).` ~ op ~ `("id");`);
        assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1, op);
    }
}

@("grouped: a table past the memory of values stops the program")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 256;
    const error = errorOf(run(`return logs(1).groupBy("payload");`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("groupingOf: a column, columns, or a regular expression with its group and options")
unittest
{
    foreach (op; ["groupBy", "distinct"])
    {
        foreach (args; [``, `1`, `[]`, `["tag", 1]`, `"tag", 1`, `re("(a)")`, `re("(a)"), 1.5`, `re("(a)"), 1, 2`,
                `re("(a)"), 1, {column: 5}`, `re("(a)"), 1, {}, 3`, `col("tag")`,
                `["a","b","c","d","e","f","g","h","i","j"]`])
            refusedWithHint("return logs(1)." ~ op ~ "(" ~ args ~ ");", op);
        foreach (args; [`"nope"`, `["tag", "tag"]`, `re("(a)"), 2`, `re("(a)"), "nope"`, `re("(a)"), 1, {column: "nope"}`])
        {
            const code = "return logs(1)." ~ op ~ "(" ~ args ~ ");";
            const error = errorOf(run(code));
            assert(error.kind == ScriptErrorKind.badArgument && error.where == op, code ~ ": " ~ error.where);
        }
    }
}

@("topMessages: the most frequent templates of the texts, the least with least, apart for each sender by per")
unittest
{
    const t = tableOf(run(`return logs(1).topMessages(2);`));
    assert(fieldsOf(t) == ["template", "count", "records"]);
    assert(t.rowCount == 2 && rowOf(t, 0) == ["connected id=#", "1", "[0]"] && rowOf(t, 1) == ["retry # of #", "1", "[1]"],
        "a tie by the first record");
    const least = tableOf(run(`return logs(1).topMessages(1, {least: true});`));
    assert(least.rowCount == 1 && rowOf(least, 0)[0] == "connected id=#");
    const per = tableOf(run(`return logs(1).topMessages(9, {per: ["tag"]});`));
    assert(fieldsOf(per) == ["template", "col.tag", "count", "records"] && per.rowCount == 4
        && rowOf(per, 2) == ["failed id=#", "Disk", "1", "[2]"]);
    const one = tableOf(run(`return logs(1).topMessages(9, {per: "tag"});`));
    assert(fieldsOf(one) == fieldsOf(per) && one.rowCount == 4 && rowOf(one, 2) == rowOf(per, 2), "a column as a string");
}

@("topMessages: a count from 1, options per and least only")
unittest
{
    foreach (args; [``, `"2"`, `-1`, `1.5`, `2, 3`, `2, {per: 1}`, `2, {per: [1]}`, `2, {least: 1}`, `2, {}, 3`])
        refusedWithHint("return logs(1).topMessages(" ~ args ~ ");", "topMessages");
    foreach (args; [`0`, `2, {per: ["nope"]}`, `2, {per: ["tag", "tag"]}`])
    {
        const error = errorOf(run("return logs(1).topMessages(" ~ args ~ ");"));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "topMessages", args ~ ": " ~ error.where);
    }
}

@("extract: a row a record a group of a regular expression is found in: the record, the value")
unittest
{
    const t = tableOf(run(`return logs(1).extract(re("id=(\\d+)"), 1);`));
    assert(fieldsOf(t) == ["record", "value"] && t.rowCount == 2 && rowOf(t, 0) == ["0", "42"] && rowOf(t, 1) == ["2", "7"]);
    const named = tableOf(run(`return logs(1).extract(re("id=(?<n>\\d+)"), "n");`));
    assert(named.rowCount == 2 && rowOf(named, 1) == ["2", "7"]);
    const column = tableOf(run(`return logs(1).extract(re("^(.)"), 1, {column: "tag"});`));
    assert(column.rowCount == 4 && rowOf(column, 3) == ["3", "D"]);
}

@("extract: a set past the rows of a table is refused before the scan")
unittest
{
    ScriptLimits limits;
    limits.tableRows = 3;
    const error = errorOf(run(`return logs(1).extract(re("(a)"), 1);`, limits));
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "extract" && error.hint.canFind(".slice("),
        error.message ~ " | " ~ error.hint);
    assert(tableOf(run(`return logs(1).slice(0, 3).extract(re("(i)"), 1);`, limits)).rowCount == 2);
}

@("extract: a regular expression, its group and {column}")
unittest
{
    foreach (args; [``, `"tag"`, `re("(a)")`, `re("(a)"), 1.5`, `re("(a)"), 1, 2`, `re("(a)"), 1, {column: 5}`,
            `re("(a)"), 1, {}, 3`])
        refusedWithHint("return logs(1).extract(" ~ args ~ ");", "extract");
}

version (unittest)
{
    import log_script.script_api : logcatTime;
}

@("histogram: the records a step of time from the first record of the set, or from an origin")
unittest
{
    enum t = `const t = +logs(1).firstTimeUtc();`; // 120 ms of the test log
    const fromFirst = tableOf(run(`return logs(1).histogram(3);`));
    assert(fieldsOf(fromFirst) == ["time", "count"] && fromFirst.rowCount == 2);
    assert(rowOf(fromFirst, 0) == [logcatTime(120).to!string, "3"] && rowOf(fromFirst, 1) == [logcatTime(123).to!string, "1"]);
    foreach (origin; [`t + 1`, `new Date(t + 1)`, `logs(1).slice(1, 1).firstTimeUtc()`])
    {
        const from = tableOf(run(t ~ `return logs(1).histogram(3, {origin: ` ~ origin ~ `});`));
        assert(from.rowCount == 2 && rowOf(from, 0) == [logcatTime(118).to!string, "1"]
            && rowOf(from, 1) == [logcatTime(121).to!string, "3"], origin);
    }
    assert(tableOf(run(`return logs(1).slice(0, 0).histogram(3);`)).rowCount == 0, "an empty set");
}

@("histogram: of a log of a time since boot, steps of milliseconds since boot")
unittest
{
    const fromFirst = tableOf(run(`return logs(3).histogram(1000);`));
    assert(fromFirst.rowCount == 1 && rowOf(fromFirst, 0) == ["1500000000", "2"]);
    const fromZero = tableOf(run(`return logs(3).histogram(1000, {origin: 0});`));
    assert(fromZero.rowCount == 2 && rowOf(fromZero, 0) == ["1000000000", "1"] && rowOf(fromZero, 1) == ["2000000000", "1"]);
}

@("histogram: the caveats of the set kept")
unittest
{
    const trimmed = run(`return logs(2).histogram(1000);`);
    assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1);
}

@("histogram: a step of milliseconds above 0, an origin of the time of the log")
unittest
{
    foreach (args; [``, `"1"`, `NaN`, `1, 2`, `1, {origin: "x"}`, `1, {}, 3`, `1, {origin: logs(1).at(0)}`])
        refusedWithHint("return logs(1).histogram(" ~ args ~ ");", "histogram");
    foreach (args; [`1000, {origin: logs(1).firstTimeUtc()}`, `1000, {origin: new Date(0)}`])
        refusedWithHint("return logs(3).histogram(" ~ args ~ ");", "histogram");
    foreach (args; [`0`, `-1`])
    {
        const error = errorOf(run("return logs(1).histogram(" ~ args ~ ");"));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "histogram", args ~ ": " ~ error.where);
    }
}

@("table.slice: its rows by position, fewer at its end")
unittest
{
    const table = tableOf(run(`return logs(1).materialize(["tag"]).slice(2, 5);`));
    assert(table.rowCount == 2 && table.cell(0, 0).match!((long n) => n == 2, _ => false));
    assert(tableOf(run(`return logs(1).materialize(["tag"]).slice(9, 1);`)).rowCount == 0);
    assert(errorOf(run(`return logs(1).materialize(["tag"]).slice(-1, 1);`)).where == "slice");
}

@("table.count: how many rows a table has")
unittest
{
    assert(numberOf(run(`return logs(1).groupBy("tag").count();`)) == 2);
    assert(numberOf(run(`return logs(1).slice(0, 0).materialize().count();`)) == 0);
    assert(errorOf(run(`return logs(1).groupBy("tag").count(1);`)).where == "count");
}

@("table.at: a row as an object of its fields: numbers, texts, times, null, record sets")
unittest
{
    enum tags = `const t = logs(1).groupBy("tag");`;
    assert(numberOf(run(tags ~ `const g = t.at(0); return g["col.tag"] === "Net" && g.count === 2 ? 1 : 0;`)) == 1);
    assert(recordsOf(run(tags ~ `return t.at(1).records;`)) == [2, 3], "a set of the group");
    assert(recordsOf(run(tags ~ `return t.at(1).records.first(text(re("id")));`)) == [2], "a set like any other");
    assert(isNone(run(tags ~ `return t.at(2);`)), "null past the end");
    assert(numberOf(run(`const t = logs(1).groupBy(re("id=(\\d+)"), 1); return t.at(2).value === null ? 1 : 0;`)) == 1,
        "null of no value");
    assert(numberOf(run(`const r = logs(1).materialize(["time"]).at(1);
        return r.record === 1 && +r["col.time"] === +logs(1).slice(1, 1).firstTimeUtc() ? 1 : 0;`)) == 1, "a time");
    assert(fractionOf(run(`return logs(3).histogram(1000).at(0).time;`)) == 1500, "a time since boot: milliseconds");
    assert(numberOf(run(tags ~ `let n = 0; for (let i = 0; i < t.count(); ++i) n += t.at(i).records.count();
        return n;`)) == 4, "the groups walked through");
}

@("table.at: the caveats of the table go with its values")
unittest
{
    const number = run(`const n = logs(2).groupBy("id").at(0).count; return n;`);
    assert(numberOf(number) == 2 && number.value.caveats.trimmed.length == 1, "records 2 and 3 of one id");
    const set = run(`return logs(2).groupBy("id").at(0).records;`);
    assert(set.ok && set.value.caveats.trimmed.length == 1);
}

@("table.at: a whole position from 0")
unittest
{
    foreach (args; [``, `-1`, `"0"`, `1.5`, `0, 1`])
        refusedWithHint(`return logs(1).groupBy("tag").at(` ~ args ~ `);`, "at");
}

@("table.sortBy: the rows of a table by a field, ascending or descending, stable; no value last")
unittest
{
    enum ids = `const t = logs(1).groupBy(re("id=(\\d+)"), 1);`; // 42, 7, none
    const down = tableOf(run(ids ~ `return t.sortBy("count", {descending: true});`));
    assert(rowOf(down, 0) == ["-", "2", "[1, 3]"] && rowOf(down, 1)[0] == "42" && rowOf(down, 2)[0] == "7");
    const up = tableOf(run(ids ~ `return t.sortBy("value");`));
    assert(rowOf(up, 0)[0] == "42" && rowOf(up, 1)[0] == "7" && rowOf(up, 2)[0] == "-");
    assert(tableOf(run(ids ~ `return t.sortBy("value", {descending: true});`)).rowOf(0)[0] == "7");
}

@("table.sortBy: a field of values, {descending}")
unittest
{
    foreach (args; [``, `1`, `"count", 1`, `"count", {descending: 1}`, `"count", {}, 2`])
        refusedWithHint(`return logs(1).groupBy("tag").sortBy(` ~ args ~ `);`, "sortBy");
    foreach (args; [`"nope"`, `"records"`])
    {
        const error = errorOf(run(`return logs(1).groupBy("tag").sortBy(` ~ args ~ `);`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "sortBy", args ~ ": " ~ error.where);
    }
}

@("table.at: the sets of its cells are counted with the table, not again for each row read")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 4096;
    const walked = run(`const t = logs(1).groupBy("tag");
        for (let k = 0; k < 10000; ++k) t.at(k % 2).records; return 1;`, limits);
    assert(walked.ok, walked.error.message);
}

@("table.sortBy: with table.slice, only its new array of rows counted: the cells are shared")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 4096;
    const sorted = run(`const t = logs(1).groupBy("tag"); for (let k = 0; k < 50; ++k) t.sortBy("count"); return 1;`,
        limits);
    assert(sorted.ok, sorted.error.message);
    const sliced = run(`const t = logs(1).groupBy("tag"); for (let k = 0; k < 50; ++k) t.slice(0, 2); return 1;`,
        limits);
    assert(sliced.ok, sliced.error.message);
}
