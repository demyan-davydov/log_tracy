//! StatisticsCounts: how many records of a log have each level, and each value of the columns summed up on the File Info
//! page (ColumnInfo.inStatistics: the app, the ECU, the type of DLT), counted by passes of LogIndex as they are asked for
//! (LogIndex.countStatistics): the records covered so far, what the ring of a stream let go taken out again. StatisticsTally:
//! the records of a block, a block a thread. CountedRecords: what was counted, to be read off the lock;
//! which values the page tells by name is the window's to choose (ui/log_statistics_json).
//!
//! A value may be any text, so the values told apart are bounded (maxValues a column): a record of one more is counted
//! too, but with no name (unnamed). The sums are exact whatever the log. The name of a value is lost if it is first met
//! when there is no room; the room of a value whose records are all gone is free again. No value is a value too, the
//! empty one, which always has room.
//!
//! Not thread-safe: the worker of a pass adds to it under the mutex of the index, the UI thread reads it so.
module domain.index.statistics_counts;

import log_core.log_format : ColumnInfo, ColumnKind;
import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage;
import log_core.value_presence : ValuePresence;
import utils.key_table : KeyTable;

//! The values of a column told apart, at most, besides no value
enum size_t maxValues = 1024;

//! The columns of a format summed up, at most (ColumnInfo.inStatistics)
enum size_t maxStatisticsColumns = 4;

//! The records of a range by their level: LogLevel.None, those with none
struct LevelTally
{
    //! One count per LogLevel, by its value
    ulong[LogLevel.max + 1] byLevel;

    //! A value past the levels (of a format that reads it from the bytes) counts as none
    void add(LogLevel level) pure nothrow @nogc @safe
    {
        ++byLevel[level <= LogLevel.max ? level : LogLevel.None];
    }

    //! Adds the records of another range
    void add(in LevelTally other) pure nothrow @nogc @safe
    {
        byLevel[] += other.byLevel[];
    }

    private void remove(in LevelTally other) pure nothrow @nogc @safe
    {
        byLevel[] -= other.byLevel[];
    }
}

//! A column summed up
struct StatisticsColumn
{
    string id;
    private ValuePresence _presence;
    private const(string)[] _labels; // Enum

    // The value of a key of ValueTally as a filter names it (Condition.values)
    private string nameOf(scope const(wchar)[] key) const pure
    {
        import std.array : array;
        import std.utf : byChar;

        if (key.length == 0)
            return "";
        if (_presence.kind == ColumnKind.Enum)
            return _labels[key[0]];
        return key.byChar.array.idup; // no throw: a unit that is no text is replaced
    }
}

//! @returns the columns of `columns` summed up (ColumnInfo.inStatistics), in their order
StatisticsColumn[] statisticsColumns(const(ColumnInfo)[] columns) pure
{
    StatisticsColumn[] result;
    foreach (ref column; columns)
        if (column.inStatistics)
        {
            assert(column.kind == ColumnKind.Text || column.kind == ColumnKind.Enum && column.labels.length <= wchar.max);
            result ~= StatisticsColumn(column.id, ValuePresence(column), column.labels);
        }
    assert(result.length <= maxStatisticsColumns);
    return result;
}

// The records of a block by the value of one column, always the same one. It is moved, never copied
private struct ValueTally
{
    // The memory of the values told apart, at most: every one of a block of ids of 4 characters fits. Only long texts, each
    // of its own, don't: their records are unnamed, those of a value known from the blocks before too
    enum size_t maxBytes = 1 << 20;

    KeyTable!() values; // by the UTF-16 of a text, by the place of a label as one unit; no units: no value
    ulong unnamed;
    private uint _last; // the value added last, if there is any: records in a row often have one

    void add(ref const StatisticsColumn column, scope ref const(LogMessage!wchar) msg) nothrow @nogc
    {
        if (!column._presence.of(msg))
            count(null);
        else if (column._presence.kind == ColumnKind.Enum)
        {
            const wchar[1] label = [cast(wchar) msg.number(column._presence.field)];
            count(label[]);
        }
        else
            count(msg.text(column._presence.field));
    }

    const(wchar)[] key(uint id) const pure nothrow @nogc return
    {
        return cast(const(wchar)[]) values.bytes(id);
    }

    private void count(scope const(wchar)[] text) nothrow @nogc
    {
        const key = cast(const(ubyte)[]) text;
        if (_last < values.length && values.bytes(_last) == key)
            return values.addTo(_last, item: 0); // only the counts are used, not which record it was
        uint id;
        bool fresh;
        if (key.length && values.memoryBytes >= maxBytes && !values.find(key, id))
            ++unnamed;
        else
            _last = values.add(key, item: 0, fresh: fresh);
    }
}

//! The records of a block, by level and by the values of the columns summed up
struct StatisticsTally
{
    private LevelTally _levels;
    private ValueTally[maxStatisticsColumns] _values; // by column

    //! @param columns - StatisticsCounts.columns, the same ones for every record
    void add(scope const(StatisticsColumn)[] columns, scope ref const(LogMessage!wchar) msg) nothrow @nogc
    {
        _levels.add(msg.level);
        foreach (i, ref column; columns)
            _values[i].add(column, msg);
    }
}

//! A value and its records
struct ValueCount
{
    string value;
    ulong count;
}

//! The records counted by the values of one column
struct ColumnCounts
{
    string columnId;
    ulong noValue; //!< the records with no value
    ulong unnamed; //!< those counted with no name: which values they had is not known. Those of a value met when there was no
                   //!< room for one more (maxValues), or in a block of too many long texts (ValueTally.maxBytes)
    ValueCount[] values; //!< the values told apart, each with some records, in no order. More of their records may be `unnamed`
}

//! The records counted: a copy, which goes on after the lock is let go
struct CountedRecords
{
    LevelTally levels;
    ColumnCounts[] columns; //!< those summed up, in their order in the log
}

struct StatisticsCounts
{
    //! The records a span keeps its own counts of, at least (one `add` is never split): the ring of a stream lets them go
    //! together
    enum size_t spanLength = 4096;

    // A value of a column with its records. Its place in ColumnTotal.values is its number, given to another once it has none
    private struct Value
    {
        wstring key; // of ValueTally
        string name;
        ulong count;
    }

    // The records of a column
    private struct ColumnTotal
    {
        Value[] values; // the first is no value, there for good: put by the constructor of StatisticsCounts, as one written here
            // would be one array that every column shares
        uint[wstring] numbers; // of the values that are there, by their keys; no value left out
        uint[] free; // the numbers no value has
        ulong unnamed; // of the values that found no room

        // The number of the value of `key`, a new one's too; false: there is no room for it
        bool numberOf(ref const StatisticsColumn column, scope const(wchar)[] key, out uint number)
        {
            if (key.length == 0)
                return true; // the first
            if (const known = key in numbers)
            {
                number = *known;
                return true;
            }
            if (numbers.length >= maxValues)
                return false;
            if (free.length)
            {
                number = free[$ - 1];
                free = free[0 .. $ - 1];
            }
            else
            {
                number = cast(uint) values.length;
                values ~= Value.init;
            }
            const kept = key.idup;
            values[number] = Value(kept, column.nameOf(key));
            numbers[kept] = number;
            return true;
        }

        void remove(uint number, ulong count)
        {
            auto value = &values[number];
            value.count -= count;
            if (value.count || number == 0)
                return;
            numbers.remove(value.key);
            *value = Value.init;
            free ~= number;
        }
    }

    // The records [from, end). Its counts go by the numbers of the values: a name for each span would be most of the
    // memory of a stream of many values
    private struct Span
    {
        static struct Column
        {
            uint[] counts; // by the number of the value; past its end: none
            ulong unnamed;
        }

        size_t from, end;
        LevelTally levels;
        Column[] columns;
    }

    private StatisticsColumn[] _columns;
    private bool _letsGo;
    private LevelTally _levels;
    private ColumnTotal[] _totals; // by column
    private Span[] _spans; // of a log that lets its records go: in the order of the records, those left
    private size_t _covered;

    //! @param columns - of the format of the log
    //! @param letsGo - the earliest records may go (dropBefore), as those of a stream; if not, no spans are kept
    //! @param first - the first record to count
    this(const(ColumnInfo)[] columns, bool letsGo, size_t first) pure
    {
        _columns = statisticsColumns(columns);
        _letsGo = letsGo;
        foreach (ref column; _columns)
            _totals ~= ColumnTotal([Value.init]);
        _covered = first;
    }

    //! What the tally of a block is filled by
    const(StatisticsColumn)[] columns() const pure nothrow @nogc
    {
        return _columns;
    }

    //! @returns the records before it are counted: the next ones to add start there
    size_t covered() const pure nothrow @nogc @safe
    {
        return _covered;
    }

    //! The records [covered, end) are counted: `block`
    void add(size_t end, ref const StatisticsTally block)
    {
        assert(end >= _covered);
        // A growing log is counted a few records at a time: they join the last span till it is long enough
        if (_letsGo && (_spans.length == 0 || _spans[$ - 1].end - _spans[$ - 1].from >= spanLength))
            _spans ~= Span(_covered, _covered, LevelTally.init, new Span.Column[_columns.length]);
        auto span = _letsGo ? &_spans[$ - 1] : null;
        _levels.add(block._levels);
        if (span !is null)
        {
            span.levels.add(block._levels);
            span.end = end;
        }
        foreach (i, ref column; _columns)
            addColumn(column, block._values[i], _totals[i], span is null ? null : &span.columns[i]);
        _covered = end;
    }

    private static void addColumn(ref const StatisticsColumn column, ref const ValueTally tally, ref ColumnTotal total,
        Span.Column* span)
    {
        ulong unnamed = tally.unnamed;
        foreach (id; 0 .. cast(uint) tally.values.length)
        {
            const count = tally.values.count(id);
            uint number;
            if (!total.numberOf(column, tally.key(id), number))
            {
                unnamed += count;
                continue;
            }
            total.values[number].count += count;
            if (span is null)
                continue;
            if (span.counts.length <= number)
                span.counts.length = number + 1;
            span.counts[number] += cast(uint) count;
        }
        total.unnamed += unnamed;
        if (span !is null)
            span.unnamed += unnamed;
    }

    //! The records before `first` are gone
    void dropBefore(size_t first)
    {
        assert(_letsGo || _levels == LevelTally.init, "counted for a log that lets nothing go: there are no spans to take out");
        while (_spans.length && _spans[0].end <= first)
        {
            _levels.remove(_spans[0].levels);
            foreach (i, ref gone; _spans[0].columns)
            {
                _totals[i].unnamed -= gone.unnamed;
                foreach (number, count; gone.counts)
                    if (count)
                        _totals[i].remove(cast(uint) number, count);
            }
            _spans[0] = Span.init; // the slice still holds it: nothing of it for the collector
            _spans = _spans[1 .. $];
        }
        if (_covered < first)
            _covered = first;
    }

    //! @returns the records counted and not let go. After a trim it may still have some of those gone: a span goes once
    //!   all of its records did
    CountedRecords countedRecords() const
    {
        auto result = CountedRecords(_levels, new ColumnCounts[_columns.length]);
        foreach (i, ref column; result.columns)
        {
            const total = &_totals[i];
            column = ColumnCounts(_columns[i].id, total.values[0].count, total.unnamed, new ValueCount[total.numbers.length]);
            size_t at;
            foreach (ref value; total.values[1 .. $])
                if (value.count)
                    column.values[at++] = ValueCount(value.name, value.count);
            assert(at == column.values.length, "a value with no records has no number");
        }
        return result;
    }
}

version (unittest)
{
    import log_core.log_message : TimeKind;

    private immutable ColumnInfo[] testColumns = [ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("app", "App", ColumnKind.Text, 0, inStatistics: true, noneText: "-"),
        ColumnInfo("ctx", "Ctx", ColumnKind.Text, 1),
        ColumnInfo("type", "Type", ColumnKind.Enum, 2, TimeKind.None, 0, ["LOG", "CTRL"], inStatistics: true)];

    //! Adds a block of a record for each of `apps`, an Error of the type LOG; null: neither an app, nor a type, nor a level
    private void addBlock(ref StatisticsCounts counts, const(string)[] apps)
    {
        StatisticsTally block;
        foreach (app; apps)
        {
            LogMessage!wchar msg;
            msg.beginRecord();
            if (app !is null)
            {
                msg.setText(0, app);
                msg.setNumber(2, 0);
                msg.level = LogLevel.Error;
            }
            block.add(counts.columns, msg);
        }
        counts.add(counts.covered + apps.length, block);
    }

    //! `count` apps of names of their own: `prefix` and a number
    private string[] manyApps(size_t count, string prefix = "a")
    {
        import std.conv : to;

        string[] apps;
        foreach (i; 0 .. count)
            apps ~= prefix ~ i.to!string;
        return apps;
    }

    //! `counts` with the values the most frequent first, those of as many records by the text: to be compared
    ColumnCounts inOrder(ColumnCounts counts)
    {
        import std.algorithm.sorting : sort;

        counts.values.sort!((a, b) => a.count != b.count ? a.count > b.count : a.value < b.value);
        return counts;
    }

    private ColumnCounts appsOf(ref const StatisticsCounts counts)
    {
        return inOrder(counts.countedRecords.columns[0]);
    }

    private ulong errorsOf(ref const StatisticsCounts counts)
    {
        return counts.countedRecords.levels.byLevel[LogLevel.Error];
    }
}

@("LevelTally.add: a record by its level, one of no known level as with none")
unittest
{
    LevelTally tally;
    tally.add(LogLevel.Warn);
    tally.add(LogLevel.Warn);
    tally.add(LogLevel.None);
    tally.add(cast(LogLevel) 200);
    assert(tally.byLevel[LogLevel.Warn] == 2 && tally.byLevel[LogLevel.None] == 2);
}

@("StatisticsCounts: blocks make one sum, each value by its name, no value apart")
unittest
{
    auto counts = StatisticsCounts(testColumns, false, 0);
    addBlock(counts, ["rare1", "B", "A", "A", null]);
    addBlock(counts, ["rare2", "A", "B", "-"]);
    assert(counts.covered == 9 && errorsOf(counts) == 8 && counts.countedRecords.levels.byLevel[LogLevel.None] == 1);
    assert(appsOf(counts) == ColumnCounts("app", 2, 0,
        [ValueCount("A", 3), ValueCount("B", 2), ValueCount("rare1", 1), ValueCount("rare2", 1)]));
    assert(counts.countedRecords.columns.length == 2, "of a column not summed up nothing is counted");
    assert(counts.countedRecords.columns[1] == ColumnCounts("type", 1, 0, [ValueCount("LOG", 8)]));
}

@("StatisticsCounts: past the bound a new value has no name, its records are counted; one known goes on, after any others of a block")
unittest
{
    auto counts = StatisticsCounts(testColumns, false, 0);
    addBlock(counts, ["known"] ~ manyApps(maxValues + 5));
    addBlock(counts, manyApps(2 * maxValues, "b") ~ ["late", "late", "known", null]);
    const apps = appsOf(counts);
    assert(apps.values.length == maxValues && apps.values[0] == ValueCount("known", 2));
    assert(apps.unnamed == 6 + 2 * maxValues + 2);
    assert(apps.noValue == 1, "no value always has room");
}

@("StatisticsCounts: a block of long texts, each of its own, takes a bounded memory; every record is counted")
unittest
{
    import std.array : replicate;

    enum apps = 4000;
    const names = manyApps(apps, "x".replicate(250));
    StatisticsTally block;
    auto counts = StatisticsCounts(testColumns, false, 0);
    foreach (name; names)
    {
        LogMessage!wchar msg;
        msg.beginRecord();
        msg.setText(0, name);
        block.add(counts.columns, msg);
    }
    assert(block._values[0].values.memoryBytes < 2 * ValueTally.maxBytes && block._values[0].unnamed > 0);
    counts.add(apps, block);
    const counted = appsOf(counts);
    assert(counted.unnamed + counted.values.length == apps, "each of one record");
}

@("StatisticsCounts: a log that lets nothing go keeps no counts but the sum, however long it is")
unittest
{
    auto counts = StatisticsCounts(testColumns, false, 0);
    foreach (i; 0 .. 4)
        addBlock(counts, manyApps(StatisticsCounts.spanLength));
    assert(counts._spans.length == 0);
}

@("StatisticsCounts.dropBefore: the spans gone whole are taken out, the levels and the values alike, one gone in part stays")
unittest
{
    import std.array : replicate;

    enum span = StatisticsCounts.spanLength;
    auto counts = StatisticsCounts(testColumns, true, 0);
    addBlock(counts, ["A"].replicate(3)); // a growing log: they join
    addBlock(counts, ["A"].replicate(span - 3));
    addBlock(counts, ["B"].replicate(span));
    addBlock(counts, ["A"]);
    counts.dropBefore(span - 1);
    assert(errorsOf(counts) == 2 * span + 1, "a record of the first span is left");
    assert(appsOf(counts).values == [ValueCount("A", span + 1), ValueCount("B", span)]);
    counts.dropBefore(span);
    assert(errorsOf(counts) == span + 1);
    assert(appsOf(counts).values == [ValueCount("B", span), ValueCount("A", 1)]);
    counts.dropBefore(2 * span);
    assert(errorsOf(counts) == 1 && appsOf(counts).values == [ValueCount("A", 1)] && counts.covered == 2 * span + 1);
}

@("StatisticsCounts.dropBefore: a value gone frees its room for another; the records with no name are taken out too")
unittest
{
    enum span = StatisticsCounts.spanLength;
    auto counts = StatisticsCounts(testColumns, true, 0);
    addBlock(counts, manyApps(span)); // more than the bound: some with no name
    addBlock(counts, ["new", "new"]);
    assert(appsOf(counts).values.length == maxValues && appsOf(counts).unnamed == span - maxValues + 2, "no room for it");
    counts.dropBefore(span);
    assert(appsOf(counts) == ColumnCounts("app", 0, 2));
    addBlock(counts, ["new", null, "a1"]);
    assert(appsOf(counts) == ColumnCounts("app", 1, 2, [ValueCount("a1", 1), ValueCount("new", 1)]), "there is room now");
    assert(counts._totals[0].values.length == maxValues + 1, "the numbers are given again");
}

@("StatisticsCounts.dropBefore: records gone before they were counted are not waited for")
unittest
{
    auto counts = StatisticsCounts(testColumns, true, 7);
    assert(counts.covered == 7);
    addBlock(counts, ["A", "A"]);
    counts.dropBefore(25);
    assert(counts.covered == 25 && counts.countedRecords.levels == LevelTally.init);
    addBlock(counts, ["A"]);
    assert(errorsOf(counts) == 1);
}
