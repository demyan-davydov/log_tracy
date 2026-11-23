//! What the records of a set are grouped by (Grouping): the values of some columns, a value
//! extracted by a regular expression (a Key in one role: of the opening record), or the
//! template of the text of a record (utils/text_template), apart for each sender by some
//! columns. Checked when made, resolved against the columns of a log by compile
//! (CompiledGrouping): the hash of the key of a record, and the cells of the key read from it,
//! once per group. The groups of a set, their numbers laid out by group from the keys of its
//! records (groupNumbers): a pure function, the fold that gives the keys is the log's
//! (LogSource.group). What groupBy, distinct, topMessages and extract stand on.
module log_algebra.grouping;

import log_algebra.clock : LogClock;
import log_algebra.key : CompiledKey, Key;
import log_algebra.numbers : RecordNumbers;
import log_algebra.table : Cell, Field;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;
import utils.hash64 : KeyHash;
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
    import log_core.column_lookup : columnIdsText, columnIndex;
    import log_core.log_format : ColumnKind;
    import std.algorithm.searching : canFind;

    auto compiled = new CompiledGrouping;
    compiled._kind = grouping.kind;
    compiled._clock = clock;
    final switch (grouping.kind)
    {
    case GroupingKind.columns:
        compiled._key = K.compile(grouping.key, columns, where, "grouping");
        compiled._columns = compiled._key.columns;
        compiled._fields = columnFields(compiled._columns);
        break;
    case GroupingKind.extract:
        compiled._key = K.compile(grouping.key, columns, where, "grouping");
        compiled._fields = [Field("value", CellType.text)];
        break;
    case GroupingKind.templates:
        if (!columns.canFind!(c => c.kind == ColumnKind.Payload))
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

//! @brief A grouping resolved against the columns of a log: the key of a record, and the cells
//! of the key read from it. Read from many threads at once
final class CompiledGrouping
{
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

    //! @returns true and the hash of the key of `msg` in `key`; false if it has none (a group
    //!   of an expression not found)
    bool keyOf(ref const(LogMessage!wchar) msg, out KeyHash key) const
    {
        import log_core.column_key : messageKey;

        final switch (_kind)
        {
        case GroupingKind.columns:
        case GroupingKind.extract:
            return _key.openKey(msg, key);
        case GroupingKind.templates:
            key = messageKey(msg, _columns);
            return true;
        }
    }

    //! @returns the cells of the key of `msg`, of the fields; a record with a key only
    immutable(Cell)[] cellsOf(ref const(LogMessage!wchar) msg) const
    {
        import log_algebra.cells : columnCells, utf8Of;
        import log_algebra.table : NoValue;
        import utils.text_template : templateText;

        final switch (_kind)
        {
        case GroupingKind.columns:
            return columnCells(msg, _columns, _clock);
        case GroupingKind.extract:
            string text;
            return [_key.openText(msg, text) ? immutable Cell(text) : immutable Cell(NoValue())];
        case GroupingKind.templates:
            return [immutable Cell(utf8Of(templateText(msg.payloadText)))] ~ columnCells(msg, _columns, _clock);
        }
    }
}

//! @returns the numbers of the records of each group of `chosen` (distinct keys), in its
//!   order: `records` (ascending) are of the groups `keys` (one each); the records of the groups
//!   not chosen left out. One buffer for all, each group a slice of it: 4 bytes a record
RecordNumbers[] groupNumbers(const(uint)[] records, const(KeyHash)[] keys, const(KeyHash)[] chosen) pure nothrow
in (records.length == keys.length)
{
    import std.exception : assumeUnique;

    size_t[KeyHash] indexOf;
    foreach (i, key; chosen)
        indexOf[key] = i;
    auto starts = new size_t[chosen.length + 1]; // first a count a group, then where each starts
    foreach (key; keys)
        if (auto i = key in indexOf)
            ++starts[*i + 1];
    foreach (i; 1 .. starts.length)
        starts[i] += starts[i - 1];
    auto buffer = new uint[starts[$ - 1]];
    auto next = starts[0 .. $ - 1].dup;
    foreach (k, key; keys)
        if (auto i = key in indexOf)
            buffer[next[*i]++] = records[k];
    immutable all = assumeUnique(buffer);
    auto numbers = new RecordNumbers[chosen.length];
    foreach (i; 0 .. chosen.length)
        numbers[i] = RecordNumbers.ofSorted(all[starts[i] .. starts[i + 1]]);
    return numbers;
}

version (unittest)
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.table : CellType, NoValue;
    import std.sumtype : match;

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
    ulong a, b, c;
    assert(g.keyOf(msgs[0], a) && g.keyOf(msgs[1], b) && g.keyOf(msgs[2], c));
    assert(a == c && a != b);
    assert(g.fields == [Field("col.channel", CellType.text)]);
    assert(g.cellsOf(msgs[1]).length == 1 && textOf(g.cellsOf(msgs[1])[0]) == "can1");
}

@("CompiledGrouping: by extract, the text of the group its value; a record without it has no key")
unittest
{
    const(imported!"log_core.log_format".ColumnInfo)[] columns;
    auto msgs = decoded("fail code=17\nfail code=3\nfine\nagain code=17\n", columns);
    const g = compile(Grouping.byExtract(PortableRegex.parse(`code=(\d+)`), 1), columns, LogClock.init, "groupBy");
    ulong a, b, none, d;
    assert(g.keyOf(msgs[0], a) && g.keyOf(msgs[1], b) && g.keyOf(msgs[3], d));
    assert(a == d && a != b);
    assert(!g.keyOf(msgs[2], none), "no group found: no key");
    assert(g.fields == [Field("value", CellType.text)]);
    assert(textOf(g.cellsOf(msgs[0])[0]) == "17");
}

@("CompiledGrouping: by template, the same message with other numbers one key, apart for each sender")
unittest
{
    import formats.can.candump : CandumpFormat;

    const(imported!"log_core.log_format".ColumnInfo)[] plain;
    auto msgs = decoded("retry 3 of 5\nretry 4 of 5\nboot done\n", plain);
    const g = compile(Grouping.byTemplate(), plain, LogClock.init, "topMessages");
    ulong a, b, c;
    assert(g.keyOf(msgs[0], a) && g.keyOf(msgs[1], b) && g.keyOf(msgs[2], c));
    assert(a == b && a != c);
    assert(g.fields == [Field("template", CellType.text)]);
    assert(textOf(g.cellsOf(msgs[0])[0]) == "retry # of #");

    const(imported!"log_core.log_format".ColumnInfo)[] can;
    auto frames = decoded("(1.0) can0 123#00\n(2.0) can1 123#00\n", can, new CandumpFormat());
    const per = compile(Grouping.byTemplate(["channel"]), can, LogClock.init, "topMessages");
    assert(per.keyOf(frames[0], a) && per.keyOf(frames[1], b) && a != b, "the same text of two senders");
    assert(per.fields == [Field("template", CellType.text), Field("col.channel", CellType.text)]);
    assert(textOf(per.cellsOf(frames[1])[1]) == "can1");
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

@("groupNumbers: the records of each chosen group, in the order of the groups and of their numbers")
unittest
{
    immutable uint[] records = [1, 4, 5, 9, 12, 20];
    immutable ulong[] keys = [7, 3, 7, 7, 5, 3];
    const all = groupNumbers(records, keys, [7, 3, 5]);
    assert(all.length == 3);
    assert(all[0].array == [1, 5, 9] && all[1].array == [4, 20] && all[2].array == [12]);
    const some = groupNumbers(records, keys, [3]);
    assert(some.length == 1 && some[0].array == [4, 20], "the records of the groups not chosen left out");
    assert(groupNumbers(records, keys, [99])[0].empty, "a group without records");
    assert(groupNumbers(null, null, [1])[0].empty && groupNumbers(records, keys, null).length == 0);
}

@("CompiledGrouping: the cells of a key of broken UTF-16 are written with U+FFFD, not refused")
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
    assert(textOf(byTemplate.cellsOf(msg)[0]) == "code=� at #");
    const byExtract = compile(Grouping.byExtract(PortableRegex.parse(`code=(\S+)`), 1), columns, LogClock.init,
        "groupBy");
    assert(textOf(byExtract.cellsOf(msg)[0]) == "�");
}
