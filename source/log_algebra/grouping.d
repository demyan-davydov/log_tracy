//! What the records of a set are grouped by (Grouping): the values of some columns, a value
//! extracted by a regular expression (a Key in one role: of the opening record), or the
//! template of the text of a record (utils/text_template), apart for each sender by some
//! columns. Checked when made, resolved against the columns of a log by compile
//! (CompiledGrouping): the bytes of the key of a record (log_core/column_key: the values as they
//! are shown, its cells read back from them by log_algebra/cells.keyCells, once per group). The
//! records of the groups of a set laid out by group from the group of each of its positions
//! (groupNumbers, keylessNumbers; GroupMark: no key, not decoded): pure functions, the fold that
//! gives the groups is the log's
//! (LogSource.group). What groupBy, distinct, topMessages and extract stand on.
module log_algebra.grouping;

import log_algebra.clock : LogClock;
import log_algebra.key : CompiledKey, Key;
import log_algebra.numbers : RecordNumbers;
import log_algebra.table : Field;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;
import utils.portable_regex : PortableRegex;

//! What a grouping is made of
enum GroupingKind
{
    columns, //!< the values of `Grouping.key.columns`
    extract, //!< the group of the opening expression of `Grouping.key`
    templates, //!< the template of the text of a record, and the values of `Grouping.per`
}

//! @brief What the records of a set are grouped by; checked when made
struct Grouping
{
    GroupingKind kind;
    Key key; //!< columns, extract: the key in one role, of the opening record
    immutable(string)[] per; //!< templates: the columns of the sender a template is apart for

    //! @returns a grouping by the values of the columns `ids`
    //! @throws CoreException (badArgument) if there is none
    static Grouping byColumns(immutable(string)[] ids)
    {
        return Grouping(GroupingKind.columns, Key.byColumns(ids));
    }

    //! @returns a grouping by the group number `group` of `re` (0: the whole match) in the
    //!   column `column` (none: the text of the record)
    //! @throws CoreException (badArgument) if `re` hasn't the group
    static Grouping byExtract(PortableRegex re, size_t group, string column = null)
    {
        return Grouping(GroupingKind.extract, Key.byExtract(re, re, group, column));
    }

    //! @returns ditto, by the group named `group`
    static Grouping byExtract(PortableRegex re, string group, string column = null)
    {
        return Grouping(GroupingKind.extract, Key.byExtract(re, re, group, column));
    }

    //! @returns a grouping by the key `key`: its columns, or the group its opening expression extracts
    //! @throws CoreException (badArgument) for a key of none
    static Grouping byKey(const Key key)
    {
        import log_algebra.core_error : badArgument;
        import log_algebra.key : KeyKind;

        final switch (key.kind)
        {
        case KeyKind.none:
            throw badArgument("grouping", "a grouping takes a key: columns or an expression and its group");
        case KeyKind.columns:
            return Grouping(GroupingKind.columns, key);
        case KeyKind.extract:
            return Grouping(GroupingKind.extract, key);
        }
    }

    //! @returns a grouping by the template of the text of a record, apart for each sender by
    //!   the values of the columns `per` (none: the whole log)
    //! @throws CoreException (badArgument) if a column is named twice
    static Grouping byTemplate(immutable(string)[] per = null)
    {
        import log_algebra.core_error : badArgument;
        import log_algebra.key : namedTwice;

        if (auto twice = namedTwice(per))
            throw badArgument("grouping", "the column " ~ twice ~ " is named twice");
        Grouping grouping;
        grouping.kind = GroupingKind.templates;
        grouping.per = per;
        return grouping;
    }
}

//! @returns `grouping` resolved against the columns `columns` of a log, its times read by `clock`
//! @throws CoreException (badArgument, named by `where`): a column not there, one to extract
//!   from that holds no text, a template of a log without a column of the text of its records
CompiledGrouping compile(const Grouping grouping, const(ColumnInfo)[] columns, in LogClock clock, string where)
{
    import log_algebra.cells : columnFields;
    import log_algebra.core_error : badArgument;
    import log_algebra.table : CellType;
    import K = log_algebra.key;
    import log_core.column_lookup : columnIdsText, columnIndex, firstPayloadColumn;

    auto compiled = new CompiledGrouping;
    compiled._kind = grouping.kind;
    compiled._clock = clock;
    final switch (grouping.kind)
    {
    case GroupingKind.columns:
    case GroupingKind.extract:
        compiled._key = K.compile(grouping.key, columns, clock, where, "grouping");
        compiled._columns = compiled._key.columns;
        compiled._fields = compiled._key.fields;
        break;
    case GroupingKind.templates:
        if (firstPayloadColumn(columns) < 0)
            throw badArgument(where, "the log has no column of the text of its records to group by template",
                "group by columns or by a value extracted");
        foreach (id; grouping.per)
        {
            const at = columnIndex(columns, id);
            if (at < 0)
                throw badArgument(where, "the log has no column " ~ id ~ " for a sender",
                    "its columns: " ~ columnIdsText(columns));
            compiled._columns ~= columns[at];
        }
        compiled._fields = [immutable Field("template", CellType.text)] ~ columnFields(compiled._columns);
        break;
    }
    return compiled;
}

//! @brief A grouping resolved against the columns of a log: the bytes of the key of a record (the
//! cells of the key are log_algebra/cells.keyCells of them, of the fields). Read from many
//! threads at once
final class CompiledGrouping
{
    import log_core.column_key : KeyBytes;

    private GroupingKind _kind;
    private CompiledKey _key; // columns, extract
    private const(ColumnInfo)[] _columns; // columns: of the key; templates: of the sender
    private immutable(Field)[] _fields;
    private LogClock _clock;

    private this() pure nothrow @nogc
    {
    }

    //! @returns the fields of the cells of a key
    immutable(Field)[] fields() const pure nothrow @nogc
    {
        return _fields;
    }

    //! @returns true and the bytes of the key of `msg` in `key` (cleared first); false if it has
    //!   none (a group of an expression not found)
    bool keyOf(ref const(LogMessage!wchar) msg, ref KeyBytes key) const
    {
        import log_core.column_key : writeMessageKey;

        final switch (_kind)
        {
        case GroupingKind.columns:
        case GroupingKind.extract:
            return _key.openBytes(msg, key);
        case GroupingKind.templates:
            writeMessageKey(key, msg, _columns, _clock.offset);
            return true;
        }
    }
}

//! What the group of a position of a set (RecordGroups.groupAt) is when it is no group: numbers of groups are below
//! `undecoded`
enum GroupMark : uint
{
    noKey = uint.max, //!< the record has no key: a group of an expression not found
    undecoded = uint.max - 1, //!< the record could not be decoded: of no group, nor of the records without a key
}

//! @returns the numbers of the records of each group of `chosen` (distinct numbers of groups,
//!   below `groupCount`), in its order: `numbers` are of a set, `groupAt` the group of each of
//!   its positions or a GroupMark; the records of the groups not chosen, and the marked ones, left
//!   out. One buffer for all, each group a slice of it: 4 bytes a record
RecordNumbers[] groupNumbers(RecordNumbers numbers, const(uint)[] groupAt, const(uint)[] chosen,
    size_t groupCount) pure nothrow
in (numbers.length == groupAt.length)
{
    auto placeOf = new uint[groupCount]; // the place of a group in `chosen`, by its number
    placeOf[] = notChosen;
    foreach (i, g; chosen)
    {
        assert(g < groupCount, "a group chosen that is not there");
        placeOf[g] = cast(uint) i;
    }
    return laidOut!(g => g < groupCount ? placeOf[g] : notChosen)(numbers, groupAt, chosen.length);
}

//! @returns ditto, of every group of `groupCount`, by its number
RecordNumbers[] groupNumbers(RecordNumbers numbers, const(uint)[] groupAt, size_t groupCount) pure nothrow
in (numbers.length == groupAt.length)
{
    return laidOut!(g => g < groupCount ? g : notChosen)(numbers, groupAt, groupCount);
}

//! @returns the records of `numbers` whose positions `groupAt` marks GroupMark.noKey, in order
RecordNumbers keylessNumbers(RecordNumbers numbers, const(uint)[] groupAt) pure nothrow
in (numbers.length == groupAt.length)
{
    return laidOut!(g => g == GroupMark.noKey ? 0 : notChosen)(numbers, groupAt, 1)[0];
}

private enum uint notChosen = uint.max;

// The records of `numbers` laid out by the places `placeOf` gives the groups of their positions (notChosen: left
// out), `places` of them
private RecordNumbers[] laidOut(alias placeOf)(RecordNumbers numbers, const(uint)[] groupAt, size_t places)
{
    import std.exception : assumeUnique;

    auto starts = new size_t[places + 1]; // first a count a place, then where each starts
    foreach (g; groupAt)
        if (placeOf(g) != notChosen)
            ++starts[placeOf(g) + 1];
    foreach (i; 1 .. starts.length)
        starts[i] += starts[i - 1];
    auto buffer = new uint[starts[$ - 1]];
    auto next = starts[0 .. $ - 1].dup;
    auto record = numbers.cursor; // the record of each position, beside its group
    foreach (g; groupAt)
    {
        if (placeOf(g) != notChosen)
            buffer[next[placeOf(g)]++] = record.front;
        record.popFront();
    }
    immutable all = assumeUnique(buffer);
    auto laid = new RecordNumbers[places];
    foreach (i; 0 .. places)
        laid[i] = RecordNumbers.ofSorted(all[starts[i] .. starts[i + 1]]);
    return laid;
}

version (unittest)
{
    import log_algebra.cells : keyCells;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.table : Cell, CellType, NoValue;
    import std.sumtype : match;
    import std.typecons : Nullable;

    // The records of `lines` decoded by `format` (plain text if null), and its columns
    private LogMessage!wchar[] decoded(string lines, out const(imported!"log_core.log_format".ColumnInfo)[] columns,
        imported!"log_core.log_format".LogFormat format = null)
    {
        import domain.index.test_store : storeOf, TestSource;

        auto store = storeOf(new TestSource(lines), format);
        columns = store.records.columns;
        auto all = new LogMessage!wchar[store.records.length];
        foreach (i, ref msg; all)
            assert(store.records.decode(i, msg));
        return all;
    }

    // The bytes of the key of `msg` by `g`, a copy; none if it has no key
    private Nullable!(immutable(ubyte)[]) keyBytes(const CompiledGrouping g, ref const(LogMessage!wchar) msg)
    {
        import log_core.column_key : KeyBytes;

        KeyBytes key;
        if (!g.keyOf(msg, key))
            return typeof(return).init;
        return typeof(return)(key.bytes.idup);
    }

    private string textOf(const Cell cell)
    {
        return cell.match!((string s) => s, (NoValue _) => "-", _ => "?");
    }

    private CoreErrorKind errorOf(T)(lazy T action)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        return e.error.kind;
    }
}

@("Grouping: by columns, at least one; by a group of an expression, by number or by name, one it has")
unittest
{
    assert(Grouping.byColumns(["channel"]).kind == GroupingKind.columns);
    assert(errorOf(Grouping.byColumns(null)) == CoreErrorKind.badArgument);
    const re = PortableRegex.parse(`code=(?<code>\d+)`);
    assert(Grouping.byExtract(re, 1).kind == GroupingKind.extract);
    assert(Grouping.byExtract(re, "code").key.openGroup == 1);
    assert(errorOf(Grouping.byExtract(re, 2)) == CoreErrorKind.badArgument);
    assert(errorOf(Grouping.byExtract(re, "nope")) == CoreErrorKind.badArgument);
    assert(Grouping.byTemplate().kind == GroupingKind.templates && Grouping.byTemplate(["channel"]).per == ["channel"]);
    assert(errorOf(Grouping.byColumns(["channel", "channel"])) == CoreErrorKind.badArgument, "a column twice");
    assert(errorOf(Grouping.byTemplate(["channel", "channel"])) == CoreErrorKind.badArgument);
}

@("CompiledGrouping: by columns, a key of their values and a cell a column, col.<id>")
unittest
{
    import formats.can.candump : CandumpFormat;

    const(imported!"log_core.log_format".ColumnInfo)[] columns;
    auto msgs = decoded("(1.0) can0 123#00\n(2.0) can1 123#00\n(3.0) can0 456#00\n", columns, new CandumpFormat());
    const g = compile(Grouping.byColumns(["channel"]), columns, LogClock.init, "groupBy");
    const a = keyBytes(g, msgs[0]), b = keyBytes(g, msgs[1]), c = keyBytes(g, msgs[2]);
    assert(!a.isNull && !b.isNull && a == c && a != b);
    assert(g.fields == [Field("col.channel", CellType.text)]);
    const cells = keyCells(b.get);
    assert(cells.length == 1 && textOf(cells[0]) == "can1");
}

@("CompiledGrouping: by a time column, the key and its cell on the common axis by the clock")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.log_message : TimeKind;

    const(imported!"log_core.log_format".ColumnInfo)[] columns;
    auto msgs = decoded("(1.0) can0 123#00\n", columns, new CandumpFormat());
    const g = compile(Grouping.byColumns(["time"]), columns, LogClock(TimeKind.None, 5, true), "groupBy");
    assert(g.fields == [Field("col.time", CellType.time)]);
    assert(keyCells(keyBytes(g, msgs[0]).get)[0].match!((long ns) => ns, _ => 0L) == 1_000_000_005);
}

@("CompiledGrouping: by extract, the text of the group its value; a record without it has no key")
unittest
{
    const(imported!"log_core.log_format".ColumnInfo)[] columns;
    auto msgs = decoded("fail code=17\nfail code=3\nfine\nagain code=17\n", columns);
    const g = compile(Grouping.byExtract(PortableRegex.parse(`code=(\d+)`), 1), columns, LogClock.init, "groupBy");
    const a = keyBytes(g, msgs[0]), b = keyBytes(g, msgs[1]), d = keyBytes(g, msgs[3]);
    assert(a == d && a != b);
    assert(keyBytes(g, msgs[2]).isNull, "no group found: no key");
    assert(g.fields == [Field("value", CellType.text)]);
    assert(keyCells(a.get) == [immutable Cell("17")]);
}

@("CompiledGrouping: by template, the same message with other numbers one key, apart for each sender")
unittest
{
    import formats.can.candump : CandumpFormat;

    const(imported!"log_core.log_format".ColumnInfo)[] plain;
    auto msgs = decoded("retry 3 of 5\nretry 4 of 5\nboot done\n", plain);
    const g = compile(Grouping.byTemplate(), plain, LogClock.init, "topMessages");
    const a = keyBytes(g, msgs[0]), b = keyBytes(g, msgs[1]), c = keyBytes(g, msgs[2]);
    assert(a == b && a != c);
    assert(g.fields == [Field("template", CellType.text)]);
    assert(keyCells(a.get) == [immutable Cell("retry # of #")]);

    const(imported!"log_core.log_format".ColumnInfo)[] can;
    auto frames = decoded("(1.0) can0 123#00\n(2.0) can1 123#00\n", can, new CandumpFormat());
    const per = compile(Grouping.byTemplate(["channel"]), can, LogClock.init, "topMessages");
    const x = keyBytes(per, frames[0]), y = keyBytes(per, frames[1]);
    assert(x != y, "the same text of two senders");
    assert(per.fields == [Field("template", CellType.text), Field("col.channel", CellType.text)]);
    const cells = keyCells(y.get);
    assert(cells.length == 2 && textOf(cells[1]) == "can1");
}

@("compile: a column not there, or a template of a log without a text column, a wrong argument of the operation")
unittest
{
    import log_core.log_format : ColumnInfo, ColumnKind;

    const columns = [ColumnInfo("level", "Level", ColumnKind.Level)];
    foreach (bad; [Grouping.byColumns(["nope"]), Grouping.byTemplate(), Grouping.byTemplate(["nope"])])
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(compile(bad, columns, LogClock.init, "groupBy"));
        assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "groupBy");
        import std.algorithm.searching : canFind;

        assert(!e.error.message.canFind("key"), "a grouping, not a key: " ~ e.error.message);
    }
}

version (unittest)
{
    import log_algebra.numbers : Run;

    // A set and the group of each of its positions: records 1, 4, 5, 9, 12, 20, 21, 30 in groups 0, 1, 0, 0, 2, 1,
    // no key, not decoded; the numbers written out, or as runs
    private immutable uint[] someRecords = [1, 4, 5, 9, 12, 20, 21, 30];
    private immutable uint[] someGroups = [0, 1, 0, 0, 2, 1, GroupMark.noKey, GroupMark.undecoded];

    private RecordNumbers[] bothForms()
    {
        return [RecordNumbers.of(someRecords), RecordNumbers.ofRuns([Run(1, 1), Run(4, 5), Run(9, 9), Run(12, 12),
            Run(20, 21), Run(30, 30)])];
    }
}

@("groupNumbers: the records of each chosen group, in the order of the groups and of their numbers; marks left out")
unittest
{
    foreach (numbers; bothForms)
    {
        const all = groupNumbers(numbers, someGroups, [0, 1, 2], 3);
        assert(all.length == 3);
        assert(all[0].array == [1, 5, 9] && all[1].array == [4, 20] && all[2].array == [12], "no key, not decoded: none");
        const some = groupNumbers(numbers, someGroups, [1], 3);
        assert(some.length == 1 && some[0].array == [4, 20], "the records of the groups not chosen left out");
        const reversed = groupNumbers(numbers, someGroups, [2, 0], 3);
        assert(reversed[0].array == [12] && reversed[1].array == [1, 5, 9], "in the order chosen");
        assert(groupNumbers(numbers, someGroups, [3], 4)[0].empty, "a group without records");
        assert(groupNumbers(numbers, someGroups, null, 3).length == 0);
    }
    assert(groupNumbers(RecordNumbers.init, null, [0], 1)[0].empty);
}

@("groupNumbers: the records of every group, by the number of the group; marks left out")
unittest
{
    foreach (numbers; bothForms)
    {
        const all = groupNumbers(numbers, someGroups, 4);
        assert(all.length == 4);
        assert(all[0].array == [1, 5, 9] && all[1].array == [4, 20] && all[2].array == [12] && all[3].empty);
    }
    assert(groupNumbers(RecordNumbers.init, null, 0).length == 0);
}

@("keylessNumbers: the records marked of no key, not those not decoded")
unittest
{
    foreach (numbers; bothForms)
        assert(keylessNumbers(numbers, someGroups).array == [21]);
    assert(keylessNumbers(RecordNumbers.init, null).empty);
}

@("CompiledGrouping: the cells of a key of broken UTF-8 (a surrogate encoded) are written with U+FFFD, not refused")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8("code=\xED\xA0\x80 at 5");
    }
    import log_core.log_format : ColumnInfo, ColumnKind;

    const columns = [ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    const byTemplate = compile(Grouping.byTemplate(), columns, LogClock.init, "topMessages");
    assert(textOf(keyCells(keyBytes(byTemplate, msg).get)[0]) == "code=��� at #");
    const byExtract = compile(Grouping.byExtract(PortableRegex.parse(`code=(\S+)`), 1), columns, LogClock.init,
        "groupBy");
    assert(textOf(keyCells(keyBytes(byExtract, msg).get)[0]) == "���");
}

@("CompiledGrouping: by extract, a word and a number of any script are the value as they are")
unittest
{
    const(imported!"log_core.log_format".ColumnInfo)[] columns;
    auto msgs = decoded("code=сбой7 id=٣\n", columns);
    foreach (pattern, value; [`code=(\w+)`: "сбой7", `id=(\d+)`: "٣"])
    {
        const g = compile(Grouping.byExtract(PortableRegex.parse(pattern), 1), columns, LogClock.init, "groupBy");
        const key = keyBytes(g, msgs[0]);
        assert(!key.isNull && textOf(keyCells(key.get)[0]) == value, pattern);
    }
}

@("Grouping.byKey: by the columns or the extracted group of a key; a key of none a wrong argument")
unittest
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import std.exception : collectException;

    assert(Grouping.byKey(Key.byColumns(["app"])) == Grouping.byColumns(["app"]));
    const re = PortableRegex.parse(`id=(\d+)`);
    assert(Grouping.byKey(Key.byExtract(re, re, 1, "payload")) == Grouping.byExtract(re, 1, "payload"));
    auto e = collectException!CoreException(Grouping.byKey(Key.none));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument);
}
