//! The aggregates of the record sets, run at once: a set → a table or a scalar. How many
//! (count); the groups of a set by a grouping, with their counts and records (groupBy) or
//! not (distinct); the most or the least frequent messages (topMessages); a histogram by time;
//! the time of the first and the last record with one; the least and the most time; a value extracted from each record
//! (extract); the values of some columns of a page of records (materialize); and the shaping
//! of a table for output (sortBy, slice). Each reads the log of its set once (LogSource.group,
//! timeCounts, edgeTime, timeExtent, rowsOf); topMessages up to three times: the groups counted unless their ranking
//! is kept, the first record of each message of its page read alone for its key (LogSource.keysAt), the records of
//! those messages for the values of their places (LogSource.placesOfKeys); the first two once more if a first record
//! of the page is gone (the head of a stream). A table keeps the caveats of the set
//! (docs/stories/record-sets.md, section 15). Memory: distinct by its groups (a key, its cells), topMessages by
//! its groups as it counts them (a key) and its ranking (12 bytes a message);
//! groupBy and extract the group of each record of the set too (4 bytes a record), groupBy its records laid out by
//! group (4 more); topMessages the records of the groups of its page (4 bytes each) and of each group a shape for
//! each count of places its texts have (their template and the values kept), within the budget of its page
//! (docs/experiments/2026-12-11-count-tools-vs-programs.md, docs/stories/top-messages-pages.md).
module log_algebra.aggregates;

import log_algebra.caveats : Caveated, caveatsBy;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.grouping : GroupMark, Grouping;
import log_algebra.key : Key;
import log_algebra.grouping : CompiledGrouping;
import log_algebra.log_source : GroupKeep, KeyAt, keyedRecordsWeight, LogSource, LogSources, noCells, RecordGroup;
import log_algebra.message_ranks : MessageRankings, RankedMessage;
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

// The messages of a ranking from its rank `from`, `n` at most
private inout(T)[] ranksFrom(T)(inout(T)[] ranked, size_t from, size_t n) pure nothrow @nogc
{
    const start = from < ranked.length ? from : ranked.length;
    return ranked[start .. (ranked.length - start > n ? start + n : ranked.length)];
}

// How many of the first messages of `page` are within `budget` as the ranking tells their weight before their keys are
// read (what the passes of the page take: log_source.keyedRecordsWeight; the cells of a key of `fields` columns), one
// at least
private size_t affordable(const(RankedMessage)[] page, size_t fields, size_t budget) pure nothrow @nogc
{
    import log_algebra.cells : keyCellsWeight;

    size_t bytes, taken;
    foreach (m; page)
    {
        bytes += keyedRecordsWeight(m.keyBytes, m.count) + keyCellsWeight(fields, m.keyBytes);
        if (taken > 0 && bytes > budget)
            break;
        ++taken;
    }
    return taken;
}

// How many of the first keys of `keys` were found: those before the first one not found
private size_t foundPrefix(const(KeyAt)[] keys) pure nothrow @nogc
{
    foreach (i, key; keys)
        if (!key.found)
            return i;
    return keys.length;
}

// `ranked` without the messages from its rank `from` whose keys were not found, those before the first one found
// (`keys`: of the messages from `from`, the first not found)
private immutable(RankedMessage)[] withoutGoneFirst(immutable(RankedMessage)[] ranked, size_t from,
    const(KeyAt)[] keys) pure nothrow
in (keys.length && !keys[0].found && from + keys.length <= ranked.length)
{
    size_t gone = 1;
    while (gone < keys.length && !keys[gone].found)
        ++gone;
    return ranked[0 .. from] ~ ranked[from + gone .. $];
}

// The ranking of the messages of `set` by `compiled` (templates apart for each sender): the most frequent first, the
// least with `least`, ties by first records. One pass counting the groups alone (LogSource.group), no cells
private immutable(RankedMessage)[] countedRanking(LogSource source, const ComputedRecords set,
    const CompiledGrouping compiled, bool least, string where)
{
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;
    import std.exception : assumeUnique;

    import std.functional : toDelegate;

    const found = source.group(set, compiled, GroupKeep.counts, where, toDelegate(&noCells)).groups;
    auto ids = allGroups(found.length); // in the order of their first records: a stable sort keeps it for a tie
    ids.sort!((x, y) => least ? found[x].count < found[y].count : found[x].count > found[y].count,
        SwapStrategy.stable);
    auto ranked = new RankedMessage[ids.length];
    foreach (i, id; ids)
        ranked[i] = RankedMessage(cast(uint) found[id].count, found[id].first, cast(uint) found[id].keyBytes);
    return assumeUnique(ranked);
}

// The numbers of `count` groups, in order
private uint[] allGroups(size_t count) pure nothrow
{
    auto ids = new uint[count];
    foreach (i, ref id; ids)
        id = cast(uint) i;
    return ids;
}

//! Which rows of the ranked list of topMessages it gives: from the rank `from` (0: the first), as many as are within
//! `budget` bytes of what they keep, one at least (TopPage.init: from the first, no budget). What they keep: the
//! records of their messages, 4 bytes each, their keys (read, and in the table of the keys of the second pass), the
//! cells of their keys, the places of their texts; all but the places weighed by the ranking before a key is read,
//! the places by the second pass (LogSource.placesOfKeys), which leaves out the last rows past the budget
struct TopPage
{
    size_t from;
    size_t budget = size_t.max;
}

//! @returns the `n` most frequent templates of the texts of the records of `a` (the least
//!   frequent ones with `least`), apart for each sender by the columns `per`: a row each, the
//!   template and the sender, `count`, `records`, `filled` (the template with the values of its
//!   places put back: place_values.MessagePlaces.filled), `varying` (its places of many values:
//!   MessagePlaces.varying); the same count by their first records. A page of the list ranked so (TopPage): from
//!   its rank `from`, the rows within its budget, one at least; the table's total is the messages of the set
//!   (Table.total). The ranking (a count, a first record and the bytes of the key of each message) kept in `ranks`
//!   for the next pages of the set, or found there (null: none kept): a pass counting the groups alone unless found;
//!   then the keys of the messages of the page read from their first records (LogSource.keysAt), and a pass for the
//!   records and the places of those alone (LogSource.placesOfKeys). A ranking found whose first record of the page
//!   is gone (the head of a stream) is counted anew, once, as one counted whose first message is gone already; messages
//!   still gone first on the page are left out of the ranking (and of the total); the page ends before a message whose
//!   first record is gone, so that `from` plus its rows is where the next begins
//! @throws CoreException: badArgument for `n` of 0, a log without a text column or a column
//!   of `per` not there; logClosed; cancelled
Caveated!Table topMessages(LogSources logs, const Caveated!ComputedRecords a, size_t n,
    immutable(string)[] per = null, bool least = false, in TopPage page = TopPage.init, MessageRankings ranks = null)
{
    import log_algebra.core_error : badArgument;
    import log_algebra.cells : keyCells;
    import log_algebra.grouping : compile;
    import log_algebra.key : namedTwice;
    import log_algebra.log_ref : sharedReading;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;

    enum op = "topMessages";
    if (n == 0)
        throw badArgument(op, "no message asked for", "ask for 1 or more");
    if (auto twice = namedTwice(per)) // before the grouping is made: an error of topMessages
        throw badArgument(op, "the column " ~ twice ~ " is named twice", "name each column of the sender once");
    auto source = logs.of(a.value.reading.log.log, op);
    const compiled = compile(Grouping.byTemplate(per), source.columns, source.reading.clock, op);
    // The ranking: kept, or counted and kept
    immutable(RankedMessage)[] ranked;
    const texts = source.textsOf(a.value.reading.snapshot);
    const kept = ranks !is null && ranks.find(a.value, texts, per, least, ranked);
    if (!kept)
        ranked = countedRanking(source, a.value, compiled, least, op);
    // The page within its budget as the ranking weighs it, its keys read from the first record of each message
    RankedMessage[] chosen;
    KeyAt[] keys;
    void readPage()
    {
        chosen = ranksFrom(ranked, page.from, n).dup;
        chosen = chosen[0 .. affordable(chosen, compiled.fields.length, page.budget)];
        auto firsts = new uint[chosen.length];
        foreach (i, m; chosen)
            firsts[i] = m.first;
        keys = source.keysAt(compiled, firsts, op);
    }

    readPage();
    // A first record gone (the head of a stream): a ranking kept, or one whose first message is gone, counted anew,
    // once; the page cut before the first message gone, so that the next page begins where this one ends
    const prefix = foundPrefix(keys);
    const recount = prefix < keys.length && (kept || prefix == 0);
    if (recount)
    {
        ranked = countedRanking(source, a.value, compiled, least, op);
        readPage();
    }
    // Still gone since that count, first on the page: left out of the ranking, so that a page always moves on
    bool dropped;
    while (keys.length && !keys[0].found)
    {
        ranked = withoutGoneFirst(ranked, page.from, keys);
        dropped = true;
        readPage();
    }
    if (ranks !is null && (!kept || recount || dropped))
        ranks.keep(a.value, texts, per, least, ranked);
    chosen = chosen[0 .. foundPrefix(keys)];
    keys = keys[0 .. chosen.length];
    auto keyBytes = new immutable(ubyte)[][keys.length];
    foreach (i, key; keys)
        keyBytes[i] = key.bytes;
    // A second pass: the records and the places of the messages of the page alone, the first of them within the budget
    const found = source.placesOfKeys(a.value, compiled, keyBytes, page.budget, op);
    const reading = sharedReading(a.value.reading, source.reading, op); // of the numbers found
    auto builder = TableBuilder((compiled.fields ~ [Field("count", CellType.integer), Field("records",
        CellType.records), Field("filled", CellType.text), Field("varying", CellType.text)]).idup);
    foreach (i, ref one; found)
        builder.addRow(keyCells(keyBytes[i]) ~ [immutable Cell(cast(long) chosen[i].count),
            immutable Cell(ComputedRecords(reading, one.numbers)), immutable Cell(one.places.filled),
            immutable Cell(one.places.varying)]);
    return Caveated!Table(builder.build(ranked.length), caveatsBy(a, source.reading));
}

//! @returns a row a record of `a` the group number `group` of `re` is found in (in the column
//!   `column`; none: the text of the record), by number: its number (recordNumberField), `value`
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
    import log_algebra.cells : recordNumberField;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;

    enum op = "extract";
    auto source = logs.of(a.value.reading.log.log, op);
    const compiled = compile(byValue, source.columns, source.reading.clock, op);
    const groups = source.group(a.value, compiled, GroupKeep.records, op);
    static immutable fields = [Field(recordNumberField, CellType.integer), Field("value", CellType.text)];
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
//!   its number (recordNumberField), then the values of the columns `columns` (none: all of them), `values.<id>` each
//!   (log_algebra/cells); a record that can't be decoded, or is gone, has no row
//! @throws CoreException: badArgument for a column not there or named twice; logClosed; cancelled
Caveated!Table materialize(LogSources logs, const Caveated!ComputedRecords a, immutable(string)[] columns,
    size_t offset, size_t count)
{
    import log_algebra.cells : columnCells, columnFields, recordNumberField;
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
    auto builder = TableBuilder(([Field(recordNumberField, CellType.integer)] ~ columnFields(chosen)).idup);
    foreach (ref row; source.rowsOf(page.value, (ref const(LogMessage!wchar) msg) => columnCells(msg, chosen, clock),
            op))
        builder.addRow([immutable Cell(long(row.record))] ~ row.cells);
    return Caveated!Table(builder.build(), caveatsBy(page, source.reading));
}

//! @returns the rows of `table` by the field `field`, ascending or `descending`, stable; a cell
//!   of no value last either way; its total that of `table`: a page sorted is of the same whole list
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
    return Caveated!Table(builder.build(t.total), table.caveats);
}

//! @returns `count` rows of `table` from its position `offset`, fewer at its end; its total is the count of its own rows,
//!   of a page of a longer list too. Named by its count: it was slice, and the ends of a slice are `from` and `to` (of an
//!   array of JS, of the scripts' slice), so a call of one was read as the other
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

    // What the texts of the log of `set` are as the evaluation of `t` reads them: what its rankings are kept by
    private auto textsOf(ref TestEvaluation t, const ComputedRecords set)
        => t.evaluation.of(set.reading.log.log, "x").textsOf(set.reading.snapshot);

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
    const spans = Caveated!SpanSet(SpanSet.of([Span(log: one, from: 0, to: 2), Span(log: one, from: 4, to: 10)],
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
    assert(fieldNames(table.value) == ["values.channel", "count", "records"]);
    assert(column(table.value, "values.channel") == ["can1", "can0"], "by their first records");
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
    assert(fieldNames(table) == ["values.channel", "count"]);
    assert(column(table, "values.channel") == ["can1", "can0"] && column(table, "count") == ["2", "1"]);
}

@("topMessages: the most or the least frequent templates, ties by their first records; n of 0 a wrong argument")
unittest
{
    auto t = TestEvaluation([one: storeOf(30)]); // 25 of "line #", 5 of "line # seven"
    const most = topMessages(t.evaluation, all(t.evaluation, one), 1).value;
    assert(fieldNames(most) == ["template", "count", "records", "filled", "varying"]);
    assert(column(most, "template") == ["line #"] && column(most, "count") == ["25"]);
    import std.format : format;
    import log_algebra.utils.place_values : PlaceSummary;

    assert(column(most, "filled") == ["line #"]
        && column(most, "varying") == [format!"#1: >%s values, 1..29"(PlaceSummary.kept)]);
    const least = topMessages(t.evaluation, all(t.evaluation, one), 5, null, true).value;
    assert(column(least, "template") == ["line # seven", "line #"], "the least first; all of them, fewer than 5");
    assert(column(least, "records")[0] == "[0, 7, 14, 21, 28]");
    assert(column(least, "filled")[0] == "line {0|7|14|21|28} seven" && column(least, "varying")[0] == "",
        "up to 8 values put back");
    auto even = TestEvaluation([one: frames(["1 can0 a1", "2 can1 a2", "3 can0 a3", "4 can1 a4"])]);
    const tied = topMessages(even.evaluation, all(even.evaluation, one), 2, ["channel"]).value;
    assert(fieldNames(tied) == ["template", "values.channel", "count", "records", "filled", "varying"]);
    assert(column(tied, "values.channel") == ["can0", "can1"], "the same count: by their first records");
    assert(errorOf(topMessages(t.evaluation, all(t.evaluation, one), 0)) == CoreErrorKind.badArgument);
}

@("topMessages: a page of the ranks from `from`, the total of the messages; a budget cuts it short, one row at least")
unittest
{
    auto t = TestEvaluation([one: storeOf(30)]); // 25 of "line #", 5 of "line # seven"
    const set = all(t.evaluation, one);
    assert(topMessages(t.evaluation, set, 1).value.total == 2, "1 of 2 messages");
    const second = topMessages(t.evaluation, set, 5, null, false, TopPage(1)).value;
    assert(column(second, "template") == ["line # seven"] && column(second, "count") == ["5"] && second.total == 2);
    assert(column(second, "filled") == ["line {0|7|14|21|28} seven"], "its places summed up as on the first page");
    const rarest = topMessages(t.evaluation, set, 5, null, true, TopPage(1)).value;
    assert(column(rarest, "template") == ["line #"], "from the second rarest");
    const past = topMessages(t.evaluation, set, 5, null, false, TopPage(2)).value;
    assert(past.rowCount == 0 && past.total == 2, "past the last: no rows, the total all the same");
    const cut = topMessages(t.evaluation, set, 2, null, false, TopPage(0, 1)).value;
    assert(column(cut, "template") == ["line #"] && column(cut, "count") == ["25"] && cut.total == 2,
        "the first row whatever it keeps, the second past the budget");
}

version (unittest)
{
    // The count and the first record of each message of a ranking
    private uint[][] countsAndFirsts(const(RankedMessage)[] ranked)
    {
        uint[][] pairs;
        foreach (m; ranked)
            pairs ~= [m.count, m.first];
        return pairs;
    }
}

@("topMessages: the ranking of the set kept (MessageRankings) and the next page read by it, the same rows; by it alone")
unittest
{
    import log_algebra.message_ranks : MessageRankings, RankedMessage;

    auto t = TestEvaluation([one: storeOf(30)]); // 25 of "line #" from record 1, 5 of "line # seven" from record 0
    const set = all(t.evaluation, one);
    auto ranks = new MessageRankings(1 << 20);
    const first = topMessages(t.evaluation, set, 1, null, false, TopPage.init, ranks).value;
    immutable(RankedMessage)[] kept;
    assert(ranks.find(set.value, textsOf(t, set.value), null, false, kept) && countsAndFirsts(kept) == [[25, 1], [5, 0]]);
    assert(kept[0].keyBytes > 0 && kept[1].keyBytes > kept[0].keyBytes, "the bytes of their keys: \"line # seven\" longer");
    assert(column(first, "template") == ["line #"]);
    const second = topMessages(t.evaluation, set, 5, null, false, TopPage(1), ranks).value;
    const fresh = topMessages(t.evaluation, set, 5, null, false, TopPage(1)).value;
    assert(second.total == 2 && column(second, "template") == column(fresh, "template")
        && column(second, "count") == column(fresh, "count") && column(second, "filled") == column(fresh, "filled")
        && column(second, "records") == column(fresh, "records"), "the same page as one counted anew");
    // A ranking planted: the page follows it, not a count of the set
    auto planted = new MessageRankings(1 << 20);
    planted.keep(set.value, textsOf(t, set.value), null, false, [RankedMessage(7, 0), RankedMessage(3, 1)]);
    const byPlanted = topMessages(t.evaluation, set, 1, null, false, TopPage.init, planted).value;
    assert(column(byPlanted, "template") == ["line # seven"] && column(byPlanted, "count") == ["7"]
        && byPlanted.total == 2, "its count as the ranking says, its records and places of the set");
    assert(column(byPlanted, "filled") == ["line {0|7|14|21|28} seven"]);
    const least = topMessages(t.evaluation, set, 1, null, true, TopPage.init, planted).value;
    assert(column(least, "template") == ["line # seven"] && column(least, "count") == ["5"], "another order counted");
    // A first record of the page no longer there (the head of a stream gone): counted anew, its ranking kept anew
    auto gone = new MessageRankings(1 << 20);
    gone.keep(set.value, textsOf(t, set.value), null, false, [RankedMessage(7, 999), RankedMessage(3, 1)]);
    const anew = topMessages(t.evaluation, set, 1, null, false, TopPage.init, gone).value;
    assert(column(anew, "template") == ["line #"] && column(anew, "count") == ["25"]);
    assert(gone.find(set.value, textsOf(t, set.value), null, false, kept) && countsAndFirsts(kept) == [[25, 1], [5, 0]]);
}

@("topMessages: a ranking kept is counted anew once the last record of its set got more text, with records after it or none")
unittest
{
    import domain.index.test_store : ContinuedLines, scanRest;
    import log_algebra.message_ranks : MessageRankings;

    foreach (more; [false, true])
    {
        auto source = new TestSource("10:00 a\n10:01 b\n");
        source.complete(false);
        auto store = new RecordStore(source, new ContinuedLines);
        scanRest(store, false);
        auto t = TestEvaluation([one: store]);
        const set = all(t.evaluation, one); // a list a program kept: the same after the log grows
        auto ranks = new MessageRankings(1 << 20);
        topMessages(t.evaluation, set, 5, null, false, TopPage.init, ranks);
        source.write(more ? " fault\n10:02 c\n" : " fault\n");
        scanRest(store, false);
        t.evaluation.release();
        const now = topMessages(t.evaluation, set, 5, null, false, TopPage.init, ranks).value;
        const fresh = topMessages(t.evaluation, set, 5, null, false, TopPage.init).value;
        assert(now.total == 2 && column(now, "template") == column(fresh, "template"), "the text of now");
        assert(ranks.length == 2, "a ranking of the text of now");
        topMessages(t.evaluation, set, 5, null, false, TopPage.init, ranks);
        assert(ranks.length == 2, "found again");
    }
}

@("topMessages: a page within a budget a pass may build as its caller weighs it: shorter, not stopped")
unittest
{
    import domain.index.block_loop : scanBlockLength;
    import log_algebra.leased_log : PassGrowth;

    const n = 12 * scanBlockLength; // a seventh "line # seven", the rest "line #"
    size_t counted; // the most a pass of the groups alone tells
    {
        auto t = TestEvaluation([one: storeOf(n)], null, (in PassGrowth g) {
            counted = g.bytes > counted ? g.bytes : counted;
            return true;
        });
        distinct(t.evaluation, all(t.evaluation, one), Grouping.byTemplate());
    }
    const budget = counted + n / 7 * uint.sizeof * 2; // the table of the keys, the sevens and their places
    assert(budget < n / 2 * uint.sizeof, "the plain lines past it");
    auto t = TestEvaluation([one: storeOf(n)], null, (in PassGrowth g) => g.bytes <= budget);
    const page = topMessages(t.evaluation, all(t.evaluation, one), 2, null, true, TopPage(0, budget)).value;
    assert(column(page, "template") == ["line # seven"] && page.total == 2, "the rarest alone, of 2");
}

@("topMessages: a first page whose keys alone weigh past the budget comes short within it, not refused")
unittest
{
    import domain.index.test_store : storeOf, TestSource;
    import log_algebra.leased_log : PassGrowth;
    import std.array : replicate;

    // 100 messages of long keys, one record each: a word its own of letters past f (not hex), many times over
    string text;
    foreach (k; 0 .. 100)
    {
        const word = [cast(char)('g' + k / 20 % 20), cast(char)('g' + k % 20), 'z'];
        text ~= "message" ~ replicate(" " ~ word.idup, 500) ~ "\n";
    }
    size_t counted; // the most the pass counting them tells
    size_t keys; // the bytes of their keys
    {
        import log_algebra.message_ranks : MessageRankings;

        auto t = TestEvaluation([one: storeOf(new TestSource(text))], null, (in PassGrowth g) {
            counted = g.bytes > counted ? g.bytes : counted;
            return true;
        });
        distinct(t.evaluation, all(t.evaluation, one), Grouping.byTemplate());
        auto ranks = new MessageRankings(1 << 30);
        topMessages(t.evaluation, all(t.evaluation, one), 1, null, false, TopPage.init, ranks);
        immutable(RankedMessage)[] ranked;
        assert(ranks.find(all(t.evaluation, one).value, textsOf(t, all(t.evaluation, one).value), null, false, ranked) && ranked.length == 100);
        foreach (m; ranked)
            keys += m.keyBytes;
    }
    const budget = keys; // half the keys of the whole page, read and in the table of the second pass
    size_t most; // told by the passes past the count
    auto t = TestEvaluation([one: storeOf(new TestSource(text))], null, (in PassGrowth g) {
        if (g.groups == 0) // not the count: a pass of the page
            most = g.bytes > most ? g.bytes : most;
        return g.bytes <= (counted > budget ? counted : budget);
    });
    const page = topMessages(t.evaluation, all(t.evaluation, one), 100, null, false, TopPage(0, budget)).value;
    assert(page.rowCount > 0 && page.rowCount < 100 && page.total == 100, "a shorter page, of 100");
    assert(most > 0 && most <= budget, "its keys read and its second pass within the budget");
}

@("affordable: of a page, the first messages within the budget as the ranking weighs them, one at least")
unittest
{
    immutable page = [RankedMessage(10, 0, 100), RankedMessage(10, 1, 100), RankedMessage(10, 2, 100)];
    const one = affordable(page[0 .. 1], 0, 0);
    assert(one == 1, "the first whatever it weighs");
    assert(affordable(page, 0, size_t.max) == 3 && affordable(page, 0, 1) == 1);
    const two = affordable(page[0 .. 2], 0, size_t.max); // the weight of two exactly
    assert(two == 2 && affordable(null, 0, size_t.max) == 0);
    size_t weightOfTwo;
    foreach (budget; 0 .. 10_000)
        if (affordable(page, 0, budget) == 2)
        {
            weightOfTwo = budget;
            break;
        }
    assert(weightOfTwo > 2 * (10 * uint.sizeof + 2 * 100), "4 bytes a record and the key twice at least");
    assert(affordable(page, 3, weightOfTwo) < 2, "the cells of a key of more columns weigh more");
}

@("withoutGoneFirst: the ranking without the messages not found first from a rank, the rest kept in order")
unittest
{
    immutable ranked = [RankedMessage(9, 0), RankedMessage(8, 1), RankedMessage(7, 2), RankedMessage(6, 3),
        RankedMessage(5, 4)];
    const two = withoutGoneFirst(ranked, 1, [KeyAt(false), KeyAt(false), KeyAt(true, [1]), KeyAt(false)]);
    assert(two == [RankedMessage(9, 0), RankedMessage(6, 3), RankedMessage(5, 4)], "the two before the one found");
    assert(withoutGoneFirst(ranked, 3, [KeyAt(false), KeyAt(false)]) == ranked[0 .. 3], "all of the page gone");
}

@("foundPrefix: the keys before the first one not found")
unittest
{
    assert(foundPrefix([KeyAt(true, [1]), KeyAt(true, []), KeyAt(false), KeyAt(true, [2])]) == 2);
    assert(foundPrefix([KeyAt(false), KeyAt(true, [1])]) == 0 && foundPrefix([KeyAt(true, [1])]) == 1);
    assert(foundPrefix(null) == 0);
}

@("topMessages: no pass keeps the group of each record of the set")
unittest
{
    import log_algebra.leased_log : PassGrowth;

    PassGrowth[] reports;
    auto t = TestEvaluation([one: storeOf(30)], null, (in PassGrowth g) { reports ~= g; return true; });
    topMessages(t.evaluation, all(t.evaluation, one), 1);
    assert(reports.length > 0);
    foreach (ref r; reports)
        assert(!r.ofRecords, "no room taken for every record before the pass");
}

@("extract: a row a record the group is found in, by number: the record and the value")
unittest
{
    auto t = TestEvaluation([one: storeOf(new TestSource("fail code=17\nok\nfail code=3\ncode=17 again\n"))]);
    const re = PortableRegex.parse(`code=(?<code>\d+)`);
    const table = extract(t.evaluation, all(t.evaluation, one), re, 1).value;
    assert(fieldNames(table) == ["number", "value"]);
    assert(column(table, "number") == ["0", "2", "3"] && column(table, "value") == ["17", "3", "17"]);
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
    import formats.can.candump : CandumpFormat;

    auto t = TestEvaluation([one: frames(["1 can1 AA", "2 can0 BB", "3 can1 CC", "4 can0 DD"])]);
    t.logs.clocks[one] = LogClock(TimeKind.None, 100 * second, true);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const page = materialize(t.evaluation, a, ["channel", "time"], 1, 2);
    assert(fieldNames(page.value) == ["number", "values.channel", "values.time"]);
    assert(column(page.value, "number") == ["1", "2"] && column(page.value, "values.channel") == ["can0", "can1"]);
    assert(column(page.value, "values.time") == ["102000000000", "103000000000"], "on the common axis");
    assert(page.caveats == a.caveats);
    const whole = materialize(t.evaluation, a, null, 0, 10).value;
    string[] every = ["number"];
    foreach (ref info; (new CandumpFormat).columns)
        every ~= "values." ~ info.id;
    assert(whole.rowCount == 4 && fieldNames(whole) == every, "every column of the log");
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

    // Many rows of equal keys, past what a sort orders by insertion (stable whatever it is asked): 200 channels,
    // every third of two records
    import std.format : format;

    string[] lines, once, twice;
    foreach (i; 0 .. 200)
    {
        const channel = format!"can%s"(i);
        lines ~= "1 " ~ channel ~ " AA";
        if (i % 3 == 0)
        {
            lines ~= "2 " ~ channel ~ " BB";
            twice ~= channel;
        }
        else
            once ~= channel;
    }
    auto many = TestEvaluation([one: frames(lines)]);
    const channels = groupBy(many.evaluation, all(many.evaluation, one), Grouping.byColumns(["channel"]));
    assert(column(sortBy(channels, "count").value, "values.channel") == once ~ twice, "equal counts in their order");
    assert(column(sortBy(channels, "count", true).value, "values.channel") == twice ~ once, "descending too");
}

@("slice: the rows of a table at positions [from, to), as an array's slice; its fields and caveats kept")
unittest
{
    auto t = TestEvaluation([one: frames(["1 can1 AA", "2 can0 BB", "3 can2 CC"])]);
    auto a = all(t.evaluation, one);
    a.caveats = Caveats(null, true);
    const groups = groupBy(t.evaluation, a, Grouping.byColumns(["channel"]));
    const some = slice(groups, 1, 2);
    assert(column(some.value, "values.channel") == ["can0"] && some.caveats == a.caveats);
    assert(column(slice(groups, 1, 9).value, "values.channel") == ["can0", "can2"], "to its end");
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
    assert(column(some.value, "values.channel") == ["can0", "can2"] && some.caveats == a.caveats);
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

@("sortBy: a page of a longer list keeps the total of the list; a slice of it has its own rows")
unittest
{
    auto t = TestEvaluation([one: storeOf(30)]);
    const page = topMessages(t.evaluation, all(t.evaluation, one), 1);
    assert(sortBy(page, "count").value.total == 2 && slice(page, 0, 1).value.total == 1);
}

@("topMessages: a ranking kept is not of the records decoded by another format since (descriptions taken): counted anew")
unittest
{
    import formats.dlt.fibex : fibexOf, logFrame, parseFibex, textPdu;
    import formats.dlt.format : DltFormat, withFibex;
    import formats.dlt.testing_utils : BuildV1, bytesOf;
    import log_algebra.message_ranks : MessageRankings;

    const(ubyte)[] bytes;
    foreach (i; 0 .. 8)
    {
        BuildV1 b;
        b.extended = false;
        b.payload = bytesOf(i < 5 ? 3u : 4u);
        bytes ~= b.bytes();
    }
    auto store = storeOf(new TestSource(cast(string) bytes.idup), new DltFormat());
    auto ranks = new MessageRankings(1 << 20);
    const(Table) top()
    {
        auto t = TestEvaluation([one: store]); // a program each: the log leased anew
        return topMessages(t.evaluation, all(t.evaluation, one), 10, null, false, TopPage.init, ranks).value;
    }

    assert(top().rowCount == 1, "one message by its form, undescribed");
    store.replaceFormat(withFibex(store.format, parseFibex(fibexOf(textPdu("P_A", "Started") ~ textPdu("P_B", "Stopped"),
        logFrame("ID_3", "APP1", "CON1", "P_A") ~ logFrame("ID_4", "APP1", "CON1", "P_B")))));
    const described = top();
    assert(described.total == 2 && column(described, "template") == ["Started", "Stopped"]
        && column(described, "count") == ["5", "3"]);
}
