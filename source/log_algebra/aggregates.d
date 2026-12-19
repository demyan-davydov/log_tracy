//! The aggregates of the record sets, run at once: a set → a table or a scalar. How many
//! (count); the groups of a set by a grouping, with their counts and records (groupBy) or
//! not (distinct); the most or the least frequent messages (topMessages); a histogram by time;
//! the time of the first and the last record with one; the least and the most time; a value extracted from each record
//! (extract); the values of some columns of a page of records (materialize); and the shaping
//! of a table for output (sortBy, slice). Each reads the log of its set once (LogSource.group,
//! timeCounts, edgeTime, timeExtent, rowsOf), topMessages the records of its n groups twice
//! (then LogSource.placesOf, for the values of their places); a table keeps the caveats of the set (docs/stories/
//! record-sets.md, section 15). Memory: distinct by its groups (a key, its cells); groupBy, topMessages and
//! extract the group of each record of the set too (4 bytes a record), groupBy its records laid out by group
//! (4 more), topMessages the records and the cells of its n groups alone, and for their places 8 bytes a record
//! of them and of each group a shape for each count of places its texts have (their template and the values kept) (docs/experiments/2026-12-11-count-tools-vs-programs.md).
module log_algebra.aggregates;

import log_algebra.caveats : Caveated, caveatsBy;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.grouping : GroupMark, Grouping;
import log_algebra.key : Key;
import log_algebra.log_source : GroupKeep, LogSources, RecordGroup;
import log_algebra.spans : SpanSet;
import log_algebra.table : Table;
import log_algebra.value : Elapsed, Moment, Number;
import std.typecons : Nullable;
import utils.portable_regex : PortableRegex;

//! @returns how many records `a` has; the log is not read
Caveated!Number count(const Caveated!ComputedRecords a)
{
    return Caveated!Number(Number(cast(long) a.value.numbers.length), a.caveats);
}

//! @returns how many spans `s` has
Caveated!Number count(const Caveated!SpanSet s)
{
    return Caveated!Number(Number(cast(long) s.value.length), s.caveats);
}

//! @returns a row a group of the records of `a` by `grouping`, in the order of their first
//!   records: the cells of its key, `count`, `records`; the records without a key (a group of
//!   an expression not found) a last row of no key
//! @throws CoreException: badArgument for a grouping the log can't take; logClosed; cancelled
Caveated!Table groupBy(LogSources logs, const Caveated!ComputedRecords a, const Grouping grouping)
{
    return grouped("groupBy", logs, a, grouping, GroupKeep.records);
}

//! @returns a row a group: the cells of its key, `count`; no records kept; ditto
Caveated!Table distinct(LogSources logs, const Caveated!ComputedRecords a, const Grouping grouping)
{
    return grouped("distinct", logs, a, grouping, GroupKeep.counts);
}

// The groups of `a`, with their records or not
private Caveated!Table grouped(string op, LogSources logs, const Caveated!ComputedRecords a, const Grouping grouping,
    GroupKeep keep)
{
    import log_algebra.grouping : compile, groupNumbers, keylessNumbers;
    import log_algebra.table : Cell, CellType, Field, NoValue, TableBuilder;

    auto source = logs.of(a.value.reading.log.log, op);
    const compiled = compile(grouping, source.columns, source.reading.clock, op);
    const groups = source.group(a.value, compiled, keep, op);
    const withRecords = keep == GroupKeep.records;
    auto fields = compiled.fields ~ Field("count", CellType.integer);
    if (withRecords)
        fields ~= Field("records", CellType.records);
    auto builder = TableBuilder(fields.idup);
    const numbers = withRecords ? groupNumbers(groups.numbers, groups.groupAt, groups.groups.length) : null;
    // Rows made not to be changed: the builder takes them without a copy
    foreach (i, ref g; groups.groups)
    {
        immutable count = Cell(cast(long) g.count);
        builder.addRow(withRecords ? g.cells ~ [count, immutable Cell(ComputedRecords(groups.reading, numbers[i]))]
            : g.cells ~ count);
    }
    if (groups.keyless > 0)
    {
        auto row = new Cell[compiled.fields.length];
        row[] = Cell(NoValue());
        row ~= Cell(cast(long) groups.keyless);
        if (withRecords)
            row ~= Cell(ComputedRecords(groups.reading, keylessNumbers(groups.numbers, groups.groupAt)));
        builder.addRow(row);
    }
    return Caveated!Table(builder.build(), caveatsBy(a, source.reading));
}

// The numbers of `count` groups, in order
private uint[] allGroups(size_t count) pure nothrow
{
    auto ids = new uint[count];
    foreach (i, ref id; ids)
        id = cast(uint) i;
    return ids;
}

//! @returns the `n` most frequent templates of the texts of the records of `a` (the least
//!   frequent ones with `least`), apart for each sender by the columns `per`: a row each, the
//!   template and the sender, `count`, `records`, `filled` (the template with the values of its
//!   places put back: place_values.MessagePlaces.filled), `varying` (its places of many values:
//!   MessagePlaces.varying); the same count by their first records. Two passes: the groups, then
//!   the records of the `n` groups alone for their places (LogSource.placesOf)
//! @throws CoreException: badArgument for `n` of 0, a log without a text column or a column
//!   of `per` not there; logClosed; cancelled
Caveated!Table topMessages(LogSources logs, const Caveated!ComputedRecords a, size_t n,
    immutable(string)[] per = null, bool least = false)
{
    import log_algebra.core_error : badArgument;
    import log_algebra.grouping : compile, groupNumbers;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;

    import log_algebra.key : namedTwice;

    enum op = "topMessages";
    if (n == 0)
        throw badArgument(op, "no message asked for", "ask for 1 or more");
    if (auto twice = namedTwice(per)) // before the grouping is made: an error of topMessages
        throw badArgument(op, "the column " ~ twice ~ " is named twice", "name each column of the sender once");
    auto source = logs.of(a.value.reading.log.log, op);
    const compiled = compile(Grouping.byTemplate(per), source.columns, source.reading.clock, op);
    uint[] chosen; // the n groups, chosen while the pass still has their keys: theirs alone get cells
    const groups = source.group(a.value, compiled, GroupKeep.records, op, (const(RecordGroup)[] found) {
        // The numbers of the groups, in the order of their first records: a stable sort keeps it for a tie
        chosen = allGroups(found.length);
        chosen.sort!((x, y) => least ? found[x].count < found[y].count : found[x].count > found[y].count,
            SwapStrategy.stable);
        if (chosen.length > n)
            chosen = chosen[0 .. n];
        return chosen;
    });
    const all = groups.groups;
    const numbers = groupNumbers(groups.numbers, groups.groupAt, chosen, all.length);
    auto sets = new ComputedRecords[numbers.length];
    foreach (i, ref set; sets)
        set = ComputedRecords(groups.reading, numbers[i]);
    const places = source.placesOf(sets, op); // a second pass: the records of the groups chosen alone
    auto builder = TableBuilder((compiled.fields ~ [Field("count", CellType.integer), Field("records",
        CellType.records), Field("filled", CellType.text), Field("varying", CellType.text)]).idup);
    foreach (i, id; chosen)
        builder.addRow(all[id].cells ~ [immutable Cell(cast(long) all[id].count), immutable Cell(sets[i]),
            immutable Cell(places[i].filled), immutable Cell(places[i].varying)]);
    return Caveated!Table(builder.build(), caveatsBy(a, source.reading));
}

//! @returns a row a record of `a` the group number `group` of `re` is found in (in the column
//!   `column`; none: the text of the record), by number: `record`, `value`
//! @throws CoreException: badArgument for a group `re` hasn't, a column not there or of no
//!   text; logClosed; cancelled
Caveated!Table extract(LogSources logs, const Caveated!ComputedRecords a, PortableRegex re, size_t group,
    string column = null)
{
    return extracted(logs, a, Grouping.byExtract(re, group, column));
}

//! @returns ditto, of the group named `group`
Caveated!Table extract(LogSources logs, const Caveated!ComputedRecords a, PortableRegex re, string group,
    string column = null)
{
    return extracted(logs, a, Grouping.byExtract(re, group, column));
}

//! @returns ditto, of the group the key `key` extracts (Key.byExtract: what a program gives)
//! @throws CoreException: badArgument for a key of no expression, as above else
Caveated!Table extract(LogSources logs, const Caveated!ComputedRecords a, const Key key)
{
    import log_algebra.core_error : badArgument;
    import log_algebra.key : KeyKind;

    if (key.kind != KeyKind.extract)
        throw badArgument("extract", "it takes a regular expression and its group");
    return extracted(logs, a, Grouping.byKey(key));
}

// The values of `byValue` of each record of `a`: the groups of the value, each record by its key
private Caveated!Table extracted(LogSources logs, const Caveated!ComputedRecords a, const Grouping byValue)
{
    import log_algebra.grouping : compile;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;

    enum op = "extract";
    auto source = logs.of(a.value.reading.log.log, op);
    const compiled = compile(byValue, source.columns, source.reading.clock, op);
    const groups = source.group(a.value, compiled, GroupKeep.records, op);
    static immutable fields = [Field("record", CellType.integer), Field("value", CellType.text)];
    auto builder = TableBuilder(fields);
    auto record = groups.numbers.cursor; // the record of each position, beside its group
    foreach (g; groups.groupAt) // in the order of their numbers; a row not copied by the builder
    {
        if (g < GroupMark.undecoded)
            builder.addRow([immutable Cell(long(record.front)), groups.groups[g].cells[0]]);
        record.popFront();
    }
    return Caveated!Table(builder.build(), caveatsBy(a, source.reading));
}

//! @returns a row a step of time `step` long from `origin` of the common axis with records of
//!   `a` in it, in order: `time` (its start on the axis; of a log of a time since boot, its start
//!   since boot, a duration, as cells.columnFields gives that time), `count`; the records without
//!   a time a last row of no time. Zones are the binding's: it gives the origin (a local midnight)
//! @throws CoreException: badArgument for a step not above 0 or a log without a time column;
//!   logClosed; cancelled
Caveated!Table histogram(LogSources logs, const Caveated!ComputedRecords a, Elapsed step, Moment origin = Moment(0))
{
    import log_algebra.core_error : badArgument;
    import log_algebra.table : Cell, CellType, Field, NoValue, TableBuilder;
    import utils.time_steps : stepStart;

    enum op = "histogram";
    if (step.ns <= 0)
        throw badArgument(op, "a step of time of 0 or less", "give a step above 0");
    auto source = logs.of(a.value.reading.log.log, op);
    const clock = source.reading.clock;
    const own = clock.ofAxis(origin.ns); // the steps in the log's own time: the offset of the clock is one shift
    const counts = source.timeCounts(a.value, step.ns, own, op);
    const sinceBoot = clock.bootTimeOnly;
    auto builder = TableBuilder([Field("time", sinceBoot ? CellType.duration : CellType.time),
        Field("count", CellType.integer)]);
    foreach (ref s; counts.steps)
    {
        const start = stepStart(s.step, own, step.ns);
        builder.addRow([Cell(clock.valueTime(start)), Cell(cast(long) s.count)]);
    }
    if (counts.untimed > 0)
        builder.addRow([Cell(NoValue()), Cell(cast(long) counts.untimed)]);
    return Caveated!Table(builder.build(), caveatsBy(a, source.reading));
}

//! @returns the time of the first record of `a` (by number) with one, on the common axis by the
//!   clock of the evaluation; none if no record has one
//! @param where - the operation its errors name: the method of a program that asked
//! @throws CoreException: badArgument for a log without a time column; logClosed; cancelled
Caveated!(Nullable!Moment) firstTime(LogSources logs, const Caveated!ComputedRecords a, string where = "firstTime")
{
    return edge(where, logs, a, true);
}

//! @returns the time of the last record of `a` with one; ditto
Caveated!(Nullable!Moment) lastTime(LogSources logs, const Caveated!ComputedRecords a, string where = "lastTime")
{
    return edge(where, logs, a, false);
}

private Caveated!(Nullable!Moment) edge(string op, LogSources logs, const Caveated!ComputedRecords a, bool first)
{
    import log_algebra.log_source : Direction;

    auto source = logs.of(a.value.reading.log.log, op);
    Nullable!Moment time;
    long ns;
    if (source.edgeTime(a.value, first ? Direction.forward : Direction.backward, ns, op))
        time = Moment(source.reading.clock.onAxis(ns));
    return Caveated!(Nullable!Moment)(time, caveatsBy(a, source.reading));
}

//! The least and the most time of the records of a set on the common axis (timeExtent), and the
//! records of its log read for them: [from, end), the set's records among them, not the set's own bounds
struct MomentExtent
{
    Nullable!Moment min; //!< none if no record of the set has a time
    Nullable!Moment max; //!< ditto
    size_t from; //!< the first record of the log read: those before it were gone (a stream's head)
    size_t end; //!< the records the log had then (excluded): a growing log may have more now
}

//! @returns the least and the most time of the records of `a` (not of the first and the last
//!   record), on the common axis by the clock of the evaluation: exact, of every record of the
//!   set the log had; the records of its log they were found among
//! @param where - the operation its errors name: the method of a program that asked
//! @throws CoreException: badArgument for a log without a time column; logClosed; cancelled
Caveated!MomentExtent timeExtent(LogSources logs, const Caveated!ComputedRecords a, string where = "timeExtent")
{
    auto source = logs.of(a.value.reading.log.log, where);
    const found = source.timeExtent(a.value, where);
    auto extent = MomentExtent(Nullable!Moment.init, Nullable!Moment.init, found.reading.first,
        found.reading.snapshot);
    if (found.timed)
    {
        const clock = source.reading.clock;
        extent.min = Moment(clock.onAxis(found.min));
        extent.max = Moment(clock.onAxis(found.max));
    }
    return Caveated!MomentExtent(extent, caveatsBy(a, source.reading));
}

//! @returns a row a record of `a` from its position `offset`, `count` of them at most (by count, as sliceByCount):
//!   `record`, then the values of the columns `columns` (none: all of them), `col.<id>` each
//!   (log_algebra/cells); a record that can't be decoded, or is gone, has no row
//! @throws CoreException: badArgument for a column not there or named twice; logClosed; cancelled
Caveated!Table materialize(LogSources logs, const Caveated!ComputedRecords a, immutable(string)[] columns,
    size_t offset, size_t count)
{
    import log_algebra.cells : columnCells, columnFields;
    import log_algebra.core_error : badArgument;
    import log_algebra.key : namedTwice;
    import log_algebra.operations : sliceByCount;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;
    import log_core.column_lookup : columnIdsText, columnIndex;
    import log_core.log_format : ColumnInfo;
    import log_core.log_message : LogMessage;

    enum op = "materialize";
    auto source = logs.of(a.value.reading.log.log, op);
    const all = source.columns;
    if (auto twice = namedTwice(columns))
        throw badArgument(op, "the column " ~ twice ~ " is named twice", "name each column once");
    const(ColumnInfo)[] chosen;
    foreach (id; columns)
    {
        const at = columnIndex(all, id);
        if (at < 0)
            throw badArgument(op, "the log has no column " ~ id, "its columns: " ~ columnIdsText(all));
        chosen ~= all[at];
    }
    if (columns.length == 0)
        chosen = all;
    const clock = source.reading.clock;
    const page = sliceByCount(a, offset, count);
    auto builder = TableBuilder(([Field("record", CellType.integer)] ~ columnFields(chosen)).idup);
    foreach (ref row; source.rowsOf(page.value, (ref const(LogMessage!wchar) msg) => columnCells(msg, chosen, clock),
            op))
        builder.addRow([immutable Cell(long(row.record))] ~ row.cells);
    return Caveated!Table(builder.build(), caveatsBy(page, source.reading));
}

//! @returns the rows of `table` by the field `field`, ascending or `descending`, stable; a cell
//!   of no value last either way
//! @throws CoreException (badArgument) for a field not there, or of sets
Caveated!Table sortBy(const Caveated!Table table, string field, bool descending = false)
{
    import log_algebra.core_error : badArgument;
    import log_algebra.table : Cell, CellType, NoValue, TableBuilder;
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.range : iota;
    import std.sumtype : match;

    enum op = "sortBy";
    const t = table.value;
    const at = t.fieldIndex(field);
    if (at < 0)
        throw badArgument(op, "the table has no field " ~ field, "its fields: " ~ fieldNamesOf(t));
    if (t.fields[at].type == CellType.records)
        throw badArgument(op, "the field " ~ field ~ " holds sets: they have no order", "sort by another field");
    // -1, 0, 1 as `x` goes before, with or after `y` ascending; no value after any value
    int compared(ref const Cell x, ref const Cell y)
    {
        const xNone = x.match!((NoValue _) => true, _ => false), yNone = y.match!((NoValue _) => true, _ => false);
        if (xNone || yNone)
            return xNone == yNone ? 0 : xNone ? 1 : -1;
        const order = x.match!((long a) => y.match!((long b) => a < b ? -1 : a > b ? 1 : 0, _ => 0),
            (string a) => y.match!((string b) => a < b ? -1 : a > b ? 1 : 0, _ => 0), _ => 0);
        return descending ? -order : order;
    }

    auto order = iota(t.rowCount).array;
    order.sort!((i, j) => compared(t.cell(i, at), t.cell(j, at)) < 0, SwapStrategy.stable);
    auto builder = TableBuilder(t.fields);
    foreach (i; order)
        builder.addRow(t.row(i));
    return Caveated!Table(builder.build(), table.caveats);
}

//! @returns `count` rows of `table` from its position `offset`, fewer at its end. Named by its count: it was slice,
//!   and the ends of a slice are `from` and `to` (of an array of JS, of the scripts' slice), so a call of one was read
//!   as the other
Caveated!Table sliceByCount(const Caveated!Table table, size_t offset, size_t count)
{
    import log_algebra.table : TableBuilder;

    const t = table.value;
    auto builder = TableBuilder(t.fields);
    const end = offset >= t.rowCount ? offset : (count < t.rowCount - offset ? offset + count : t.rowCount);
    foreach (i; offset .. end)
        builder.addRow(t.row(i));
    return Caveated!Table(builder.build(), table.caveats);
}

//! @returns the rows of `table` at its positions [from, to), as an array's slice: none when `to` is `from` or
//!   before it, to its end when `to` is past it (size_t.max: to its end)
Caveated!Table slice(const Caveated!Table table, size_t from, size_t to)
{
    return sliceByCount(table, from, to == size_t.max ? size_t.max : to > from ? to - from : 0);
}

// The names of the fields of `table`, for a hint
private string fieldNamesOf(const Table table)
{
    import std.algorithm.iteration : map;
    import std.array : join;

    return table.fields.map!(f => f.name).join(", ");
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : canStore, noTime, storeOf, TestSource;
    import log_algebra.caveats : Caveats;
    import log_algebra.clock : LogClock;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.key : Key;
    import log_algebra.operations : all, numbers;
    import log_algebra.table : CellType, NoValue;
    import log_core.log_message : TimeKind;
    import std.sumtype : match;

    private enum long second = 1_000_000_000;
    private immutable one = DocumentId(1), two = DocumentId(2);

    // A store of candump frames: "<seconds> <channel> <data>" each
    private RecordStore frames(string[] lines)
    {
        import formats.can.candump : CandumpFormat;
        import std.array : split;
        import std.format : format;

        string text;
        foreach (line; lines)
        {
            const parts = line.split(" ");
            text ~= format!"(%s.000000) %s 123#%s\n"(parts[0], parts[1], parts[2]);
        }
        return storeOf(new TestSource(text), new CandumpFormat());
    }

    private CoreErrorKind errorOf(T)(lazy T action)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        return e.error.kind;
    }

    // The cells of the field `field` of `table`, as text: "-" no value, numbers in decimal,
    // sets by their numbers
    private string[] column(const Table table, string field)
    {
        import std.conv : to;

        const at = table.fieldIndex(field);
        assert(at >= 0, "no field " ~ field);
        string[] texts;
        foreach (row; 0 .. table.rowCount)
            texts ~= table.cell(row, at).match!((NoValue _) => "-", (long n) => n.to!string, (string s) => s,
                (const ComputedRecords r) => r.numbers.array.to!string);
        return texts;
    }

    private string[] fieldNames(const Table table)
    {
        string[] names;
        foreach (ref field; table.fields)
            names ~= field.name;
        return names;
    }
}

@("count: the records of a set, or the spans of a set of spans; the log not read; its caveats kept")
unittest
{
    import log_algebra.spans : Span, SpanSet;
    import log_algebra.log_ref : LogReading, LogRef;
    import utils.interval_set : Interval;

    auto t = TestEvaluation([one: storeOf(30)]);
    auto a = numbers(all(t.evaluation, one), 3, 10);
    a.caveats = Caveats(null, true);
    assert(count(a).value == Number(7) && count(a).caveats == a.caveats);
    const spans = Caveated!SpanSet(SpanSet.of([Span(one, 0, 2), Span(one, 4, 6)],
        [LogReading(LogRef(one, 1), 30)], Key.none));
    assert(count(spans).value == Number(2));
}

@("groupBy: by columns, a row a group in the order of their first records: the key, the count, the records")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can1 AA", "2 can0 BB", "3 can1 CC", "4 can0 DD", "5 can1 EE"])]);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const table = groupBy(t.evaluation, a, Grouping.byColumns(["channel"]));
    assert(fieldNames(table.value) == ["col.channel", "count", "records"]);
    assert(column(table.value, "col.channel") == ["can1", "can0"], "by their first records");
    assert(column(table.value, "count") == ["3", "2"]);
    assert(column(table.value, "records") == ["[0, 2, 4]", "[1, 3]"]);
    assert(table.caveats == a.caveats);
}

@("groupBy: by a value extracted, the records without it a last row of no key")
unittest
{
    auto t = TestEvaluation([one: storeOf(30)]); // "line <n>", " seven" every 7
    const table = groupBy(t.evaluation, all(t.evaluation, one), Grouping.byExtract(PortableRegex.parse(`(seven)`), 1))
        .value;
    assert(fieldNames(table) == ["value", "count", "records"]);
    assert(column(table, "value") == ["seven", "-"] && column(table, "count") == ["5", "25"]);
    assert(column(table, "records")[0] == "[0, 7, 14, 21, 28]");
    assert(groupBy(t.evaluation, numbers(all(t.evaluation, one), 7, 8), Grouping.byExtract(
        PortableRegex.parse(`(seven)`), 1)).value.rowCount == 1, "no row of no key without such records");
}

@("distinct: the keys and their counts, no records")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can1 AA", "2 can0 BB", "3 can1 CC"])]);
    const table = distinct(t.evaluation, all(t.evaluation, one), Grouping.byColumns(["channel"])).value;
    assert(fieldNames(table) == ["col.channel", "count"]);
    assert(column(table, "col.channel") == ["can1", "can0"] && column(table, "count") == ["2", "1"]);
}

@("topMessages: the most or the least frequent templates, ties by their first records; n of 0 a wrong argument")
unittest
{
    auto t = TestEvaluation([one: storeOf(30)]); // 25 of "line #", 5 of "line # seven"
    const most = topMessages(t.evaluation, all(t.evaluation, one), 1).value;
    assert(fieldNames(most) == ["template", "count", "records", "filled", "varying"]);
    assert(column(most, "template") == ["line #"] && column(most, "count") == ["25"]);
    assert(column(most, "filled") == ["line #"] && column(most, "varying") == ["#1: >8 values, 1..29"]);
    const least = topMessages(t.evaluation, all(t.evaluation, one), 5, null, true).value;
    assert(column(least, "template") == ["line # seven", "line #"], "the least first; all of them, fewer than 5");
    assert(column(least, "records")[0] == "[0, 7, 14, 21, 28]");
    assert(column(least, "filled")[0] == "line {0|7|14|21|28} seven" && column(least, "varying")[0] == "",
        "up to 8 values put back");
    auto even = TestEvaluation([one: frames(["1 can0 a1", "2 can1 a2", "3 can0 a3", "4 can1 a4"])]);
    const tied = topMessages(even.evaluation, all(even.evaluation, one), 2, ["channel"]).value;
    assert(fieldNames(tied) == ["template", "col.channel", "count", "records", "filled", "varying"]);
    assert(column(tied, "col.channel") == ["can0", "can1"], "the same count: by their first records");
    assert(errorOf(topMessages(t.evaluation, all(t.evaluation, one), 0)) == CoreErrorKind.badArgument);
}

@("extract: a row a record the group is found in, by number: the record and the value")
unittest
{
    auto t = TestEvaluation([one: storeOf(new TestSource("fail code=17\nok\nfail code=3\ncode=17 again\n"))]);
    const re = PortableRegex.parse(`code=(?<code>\d+)`);
    const table = extract(t.evaluation, all(t.evaluation, one), re, 1).value;
    assert(fieldNames(table) == ["record", "value"]);
    assert(column(table, "record") == ["0", "2", "3"] && column(table, "value") == ["17", "3", "17"]);
    assert(column(extract(t.evaluation, all(t.evaluation, one), re, "code").value, "value") == ["17", "3", "17"]);
}

@("histogram: the records a step of time from an origin of the common axis, the steps with records; no time last")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, 12, noTime, 25]), two: storeOf(3)]);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const table = histogram(t.evaluation, a, Elapsed(10 * second));
    assert(fieldNames(table.value) == ["time", "count"] && table.value.fields[0].type == CellType.time);
    assert(column(table.value, "time") == ["0", "10000000000", "20000000000", "-"]);
    assert(column(table.value, "count") == ["2", "1", "1", "1"]);
    assert(table.caveats == a.caveats);
    const fromFive = histogram(t.evaluation, all(t.evaluation, one), Elapsed(10 * second), Moment(5 * second)).value;
    assert(column(fromFive, "time") == ["-5000000000", "5000000000", "25000000000", "-"], "1 s, 2 s; 12 s; 25 s");
    assert(errorOf(histogram(t.evaluation, a, Elapsed(0))) == CoreErrorKind.badArgument);
    assert(errorOf(histogram(t.evaluation, all(t.evaluation, two), Elapsed(second))) == CoreErrorKind.badArgument);
}

@("histogram: steps of the common axis, by the clock of the log")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, 12])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    const table = histogram(t.evaluation, all(t.evaluation, one), Elapsed(10 * second)).value;
    assert(column(table, "time") == ["100000000000", "110000000000"] && column(table, "count") == ["2", "1"]);
}

@("histogram: of a log of a time since boot, steps of its own time, a duration since boot")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, 12])]);
    t.logs.clocks[one] = LogClock(TimeKind.SinceBoot, 100 * second);
    const table = histogram(t.evaluation, all(t.evaluation, one), Elapsed(10 * second)).value;
    assert(table.fields[0].type == CellType.duration);
    assert(column(table, "time") == ["0", "10000000000"] && column(table, "count") == ["2", "1"]);
    const fromOne = histogram(t.evaluation, all(t.evaluation, one), Elapsed(10 * second), Moment(101 * second)).value;
    assert(column(fromOne, "time") == ["1000000000", "11000000000"], "the origin on the axis, the steps in its own time");
}

@("histogram: of a log of a time since boot given the boot of its device, steps of the axis of dates")
unittest
{
    auto t = TestEvaluation([one: canStore([1, 2, 12])]);
    t.logs.clocks[one] = LogClock(TimeKind.SinceBoot, 100 * second, true);
    const table = histogram(t.evaluation, all(t.evaluation, one), Elapsed(10 * second)).value;
    assert(table.fields[0].type == CellType.time && column(table, "time") == ["100000000000", "110000000000"]);
}

@("firstTime, lastTime: of the first and the last record with a time, on the common axis; none without one")
unittest
{
    auto t = TestEvaluation([one: canStore([noTime, 3, 1, 5, noTime])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    assert(firstTime(t.evaluation, a).value.get == Moment(103 * second), "the first, not the least");
    assert(lastTime(t.evaluation, a).value.get == Moment(105 * second));
    assert(firstTime(t.evaluation, a).caveats == a.caveats);
    const none = firstTime(t.evaluation, numbers(all(t.evaluation, one), 0, 0));
    assert(none.value.isNull, "no value, no error");
}

@("timeExtent: the least and the most time of a set on the common axis, the records of the log read")
unittest
{
    auto t = TestEvaluation([one: canStore([noTime, 3, 1, 5, noTime])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const extent = timeExtent(t.evaluation, a);
    assert(extent.value.min.get == Moment(101 * second) && extent.value.max.get == Moment(105 * second),
        "the least and the most, not the first and the last");
    assert(extent.value.from == 0 && extent.value.end == 5 && extent.caveats == a.caveats);
    const none = timeExtent(t.evaluation, numbers(all(t.evaluation, one), 0, 0));
    assert(none.value.min.isNull && none.value.max.isNull && none.value.end == 5, "no time, no error");
}

@("timeExtent, firstTime, lastTime: an error names the operation its caller gives")
unittest
{
    import std.exception : collectException;

    auto t = TestEvaluation([one: storeOf(3)]);
    const a = all(t.evaluation, one);
    auto e = collectException!CoreException(timeExtent(t.evaluation, a, "timeExtentUtc"));
    assert(e !is null && e.error.where == "timeExtentUtc", e is null ? "no error" : e.error.where);
    e = collectException!CoreException(firstTime(t.evaluation, a, "firstTimeUtc"));
    assert(e !is null && e.error.where == "firstTimeUtc");
    e = collectException!CoreException(lastTime(t.evaluation, a, "lastTimeUtc"));
    assert(e !is null && e.error.where == "lastTimeUtc");
}

@("timeExtent: a log without a time column is a wrong argument")
unittest
{
    auto t = TestEvaluation([one: storeOf(3)]);
    assert(errorOf(timeExtent(t.evaluation, all(t.evaluation, one))) == CoreErrorKind.badArgument);
}

@("materialize: a page of a set, its record and the values of the columns asked for; none asked, all of them")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can1 AA", "2 can0 BB", "3 can1 CC", "4 can0 DD"])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const page = materialize(t.evaluation, a, ["channel", "time"], 1, 2);
    assert(fieldNames(page.value) == ["record", "col.channel", "col.time"]);
    assert(column(page.value, "record") == ["1", "2"] && column(page.value, "col.channel") == ["can0", "can1"]);
    assert(column(page.value, "col.time") == ["102000000000", "103000000000"], "on the common axis");
    assert(page.caveats == a.caveats);
    const whole = materialize(t.evaluation, a, null, 0, 10).value;
    assert(whole.rowCount == 4 && fieldNames(whole)[0] == "record" && whole.fields.length > 2);
    assert(errorOf(materialize(t.evaluation, a, ["nope"], 0, 1)) == CoreErrorKind.badArgument);
    assert(errorOf(materialize(t.evaluation, a, ["channel", "channel"], 0, 1)) == CoreErrorKind.badArgument);
}

@("sortBy: the rows by a field, stable, no value last either way; a field of sets or none a wrong argument")
unittest
{
    auto t = TestEvaluation([one: storeOf(30)]);
    const groups = groupBy(t.evaluation, all(t.evaluation, one), Grouping.byExtract(PortableRegex.parse(`(seven)`),
        1));
    const byCount = sortBy(groups, "count", true);
    assert(column(byCount.value, "count") == ["25", "5"] && byCount.caveats == groups.caveats);
    assert(column(sortBy(groups, "count").value, "count") == ["5", "25"]);
    assert(column(sortBy(groups, "value").value, "value") == ["seven", "-"], "no value last");
    assert(column(sortBy(groups, "value", true).value, "value") == ["seven", "-"], "last descending too");
    assert(errorOf(sortBy(groups, "records")) == CoreErrorKind.badArgument);
    assert(errorOf(sortBy(groups, "nope")) == CoreErrorKind.badArgument);
}

@("slice: the rows of a table at positions [from, to), as an array's slice; its fields and caveats kept")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can1 AA", "2 can0 BB", "3 can2 CC"])]);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const groups = groupBy(t.evaluation, a, Grouping.byColumns(["channel"]));
    const some = slice(groups, 1, 2);
    assert(column(some.value, "col.channel") == ["can0"] && some.caveats == a.caveats);
    assert(column(slice(groups, 1, 9).value, "col.channel") == ["can0", "can2"], "to its end");
    assert(slice(groups, 2, 1).value.rowCount == 0 && slice(groups, 2, 2).value.rowCount == 0, "to before from: none");
}

@("sliceByCount: the rows of a table from a position, fewer at its end; its fields and caveats kept")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can1 AA", "2 can0 BB", "3 can2 CC"])]);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const groups = groupBy(t.evaluation, a, Grouping.byColumns(["channel"]));
    const some = sliceByCount(groups, 1, 5);
    assert(column(some.value, "col.channel") == ["can0", "can2"] && some.caveats == a.caveats);
    assert(fieldNames(some.value) == fieldNames(groups.value));
    assert(sliceByCount(groups, 3, 1).value.rowCount == 0 && sliceByCount(groups, 0, 0).value.rowCount == 0);
}

@("topMessages: a column of the sender named twice is an error of topMessages")
unittest
{
    import std.exception : collectException;

    auto t = TestEvaluation([one: frames(["1 can0 AA"])]);
    auto e = collectException!CoreException(topMessages(t.evaluation, all(t.evaluation, one), 1,
        ["channel", "channel"]));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "topMessages", e.error.where);
}

@("extract: from a text column; groupBy, histogram of an empty set: no rows")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can0 AA", "2 can1 BB"]), two: canStore([1, 2])]);
    const channels = extract(t.evaluation, all(t.evaluation, one), PortableRegex.parse(`can(\d)`), 1, "channel");
    assert(column(channels.value, "value") == ["0", "1"]);
    const none = numbers(all(t.evaluation, one), 5, 9);
    assert(groupBy(t.evaluation, none, Grouping.byColumns(["channel"])).value.rowCount == 0);
    assert(histogram(t.evaluation, numbers(all(t.evaluation, two), 5, 9), Elapsed(second)).value.rowCount == 0);
}

@("firstTime: a log without a time column is a wrong argument; sortBy by a time")
unittest
{
    auto t = TestEvaluation([one: storeOf(3), two: canStore([20, 1, 12])]);
    assert(errorOf(firstTime(t.evaluation, all(t.evaluation, one))) == CoreErrorKind.badArgument);
    const steps = histogram(t.evaluation, all(t.evaluation, two), Elapsed(10 * second));
    assert(column(sortBy(steps, "time", true).value, "time") == ["20000000000", "10000000000", "0"]);
}

@("topMessages, distinct, histogram, firstTime, materialize: of a set made before the head of its log went: of the records left, marked")
unittest
{
    import domain.index.test_store : canLines, ringStore;
    import formats.can.candump : CandumpFormat;

    auto store = ringStore(canLines([1, 2, 3, 4, 5]), new CandumpFormat());
    Caveated!ComputedRecords old;
    {
        auto early = TestEvaluation([one: store]);
        old = all(early.evaluation, one);
    }
    store.trim(store.records.offsetOf(2));
    auto t = TestEvaluation([one: store]);
    static immutable log = [DocumentId(1)];

    const top = topMessages(t.evaluation, old, 5);
    assert(top.caveats.trimmed == log);
    assert(top.value.cell(0, top.value.fieldIndex("count")).match!((long v) => v, _ => -1) == 3);
    assert(distinct(t.evaluation, old, Grouping.byTemplate(null)).caveats.trimmed == log);
    assert(histogram(t.evaluation, old, Elapsed(second)).value.rowCount == 3);
    assert(histogram(t.evaluation, old, Elapsed(second)).caveats.trimmed == log);
    assert(firstTime(t.evaluation, old).value.get.ns == 3 * second);
    assert(firstTime(t.evaluation, old).caveats.trimmed == log);
    // The positions of a page are the set's, so that pages go on from one another: its records gone have no row
    const page = materialize(t.evaluation, old, null, 0, 3);
    assert(page.value.rowCount == 1 && page.caveats.trimmed == log);
    assert(materialize(t.evaluation, old, null, 3, 2).caveats.empty, "each record of the page is there");
}
