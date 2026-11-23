//! The key that pairs the records of blocks and of runs by gaps (and later the requests and answers
//! of an ASOF join): none, the values of some columns, or a value extracted from the opening
//! record and from the closing one, which must be equal. A description checked when it is
//! made, resolved against the columns of a log by compile (CompiledKey), which reads the key
//! of a record.
module log_algebra.key;

import log_core.log_format : ColumnInfo;
import utils.hash64 : KeyHash;
import utils.portable_regex : PortableRegex;

//! What a key is made of
enum KeyKind
{
    none, //!< no key: all the records pair with each other
    columns, //!< the values of `Key.columns`
    extract, //!< a group of `Key.open` in the opening record, of `Key.close` in the closing one
}

//! A key of blocks and of runs by gaps
struct Key
{
    KeyKind kind;
    immutable(string)[] columns; //!< columns: their ids
    PortableRegex open; //!< extract: on the opening record
    PortableRegex close; //!< extract: on the closing record
    size_t openGroup; //!< extract: the number of the group in `open` (0: the whole match)
    size_t closeGroup; //!< extract: in `close`
    string column; //!< extract: the id of the text column both are looked for in; empty: the text of the record

    //! @returns no key
    static Key none() pure nothrow @nogc
    {
        return Key.init;
    }

    //! @returns the key of the values of the columns `ids`, checked against a log when evaluated
    //! @throws CoreException (badArgument) if there is none, or one is named twice
    static Key byColumns(immutable(string)[] ids)
    {
        if (ids.length == 0)
            throw wrong("a key of columns names at least one column");
        if (auto twice = namedTwice(ids))
            throw wrong("the column " ~ twice ~ " is named twice");
        Key key;
        key.kind = KeyKind.columns;
        key.columns = ids;
        return key;
    }

    //! @returns the key of the group number `group` of `open` and of `close`
    //! @throws CoreException (badArgument) if one of them hasn't it
    static Key byExtract(PortableRegex open, PortableRegex close, size_t group, string column = null)
    {
        import std.format : format;

        if (group > open.groupCount || group > close.groupCount)
            throw wrong(format!"group %s is not in both expressions of the key (they have %s and %s)"(group,
                open.groupCount, close.groupCount));
        return extract(open, close, group, group, column);
    }

    //! @returns the key of the group named `group` of `open` and of `close` (its number may differ)
    //! @throws CoreException (badArgument) if one of them hasn't it
    static Key byExtract(PortableRegex open, PortableRegex close, string group, string column = null)
    {
        const inOpen = open.groupNumber(group), inClose = close.groupNumber(group);
        if (inOpen.isNull || inClose.isNull)
            throw wrong("the group " ~ group ~ " is not in both expressions of the key");
        return extract(open, close, inOpen.get, inClose.get, column);
    }

    private static Key extract(PortableRegex open, PortableRegex close, size_t openGroup, size_t closeGroup,
        string column)
    {
        Key key;
        key.kind = KeyKind.extract;
        key.open = open;
        key.close = close;
        key.openGroup = openGroup;
        key.closeGroup = closeGroup;
        key.column = column;
        return key;
    }
}

//! @returns `key` resolved against the columns `columns` of a log
//! @param what - what the key is to its operation, in its errors: a key, a grouping
//! @throws CoreException (badArgument, named by `where`): a column of the key not there, or
//!   one to extract from that holds no text
CompiledKey compile(const Key key, const(ColumnInfo)[] columns, string where, string what = "key")
{
    import log_algebra.core_error : badArgument;
    import log_core.column_lookup : columnIdsText, columnIndex;
    import log_core.log_format : ColumnKind;
    import utils.text_regex : TextRegex;

    ptrdiff_t columnOf(string id)
    {
        const at = columnIndex(columns, id);
        if (at < 0)
            throw badArgument(where, "the log has no column " ~ id ~ " for the " ~ what,
                "its columns: " ~ columnIdsText(columns));
        return at;
    }

    alias Extract = CompiledKey.Extract;
    auto compiled = new CompiledKey;
    compiled._kind = key.kind;
    final switch (key.kind)
    {
    case KeyKind.none:
        break;
    case KeyKind.columns:
        foreach (id; key.columns)
            compiled._columns ~= columns[columnOf(id)];
        break;
    case KeyKind.extract:
        compiled._open = Extract(TextRegex.of(key.open), key.openGroup);
        compiled._close = Extract(TextRegex.of(key.close), key.closeGroup);
        if (key.column.length)
        {
            const column = columns[columnOf(key.column)];
            if (column.kind != ColumnKind.Text && column.kind != ColumnKind.Payload)
                throw badArgument(where, "the column " ~ key.column ~ " of the " ~ what ~ " holds no text",
                    "extract from a text column, or from the text of the record (no column)");
            compiled._field = column.kind == ColumnKind.Text ? column.field : -1;
        }
        break;
    }
    return compiled;
}

//! @brief A key resolved against the columns of a log: the hash of the key of a record as an
//! opening one and as a closing one (equal for a key of columns). Read from many threads at once
final class CompiledKey
{
    import log_core.log_message : LogMessage;
    import utils.text_regex : TextRegex;

    // A group of an expression: what a key extracts from a record of one role
    private static struct Extract
    {
        TextRegex re;
        size_t group;
    }

    private KeyKind _kind;
    private const(ColumnInfo)[] _columns; // columns: the ones of the key
    private Extract _open, _close; // extract
    private int _field = -1; // extract: the text field; -1: the text of the record

    private this() pure nothrow @nogc
    {
    }

    //! @returns true and the hash of the key of `msg` as an opening record in `hash`; false if
    //!   it has none (a group not found). No key (Key.none): true, 0
    bool openKey(scope ref const(LogMessage!wchar) msg, out KeyHash hash) const
    {
        return keyOf(msg, _open, hash);
    }

    //! @returns ditto, as a closing record
    bool closeKey(scope ref const(LogMessage!wchar) msg, out KeyHash hash) const
    {
        return keyOf(msg, _close, hash);
    }

    //! @returns true and the text the key of an extract finds in `msg` as an opening record in
    //!   `text`; false if it finds none
    bool openText(scope ref const(LogMessage!wchar) msg, out string text) const
    in (_kind == KeyKind.extract)
    {
        import log_algebra.cells : utf8Of;

        const(wchar)[] found;
        if (!captured(msg, _open, found))
            return false;
        text = utf8Of(found);
        return true;
    }

    //! @returns ditto, as a closing record
    bool closeText(scope ref const(LogMessage!wchar) msg, out string text) const
    in (_kind == KeyKind.extract)
    {
        import log_algebra.cells : utf8Of;

        const(wchar)[] found;
        if (!captured(msg, _close, found))
            return false;
        text = utf8Of(found);
        return true;
    }

    //! @returns what the key is made of
    KeyKind kind() const pure nothrow @nogc
    {
        return _kind;
    }

    // The columns of a key of columns
    package const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        return _columns;
    }

    private bool keyOf(scope ref const(LogMessage!wchar) msg, ref const Extract extract, out KeyHash hash) const
    {
        import log_core.column_key : columnsKey;
        import utils.hash64 : Hash64;

        final switch (_kind)
        {
        case KeyKind.none:
            return true;
        case KeyKind.columns:
            hash = columnsKey(msg, _columns);
            return true;
        case KeyKind.extract:
            const(wchar)[] found;
            if (!captured(msg, extract, found))
                return false;
            Hash64 h;
            h.put(found);
            hash = h.value;
            return true;
        }
    }

    // The text the group of `extract` finds in `msg`, in `found` (a slice of its text)
    private bool captured(scope ref const(LogMessage!wchar) msg, ref const Extract extract,
        out const(wchar)[] found) const
    {
        if (_field >= 0 && !msg.hasField(_field))
            return false;
        const text = _field >= 0 ? msg.text(_field) : msg.payloadText;
        const taken = extract.re.capture(text, extract.group);
        if (!taken.found)
            return false;
        found = text[taken.start .. taken.end];
        return true;
    }
}

//! @returns the first of `ids` named again after it; null if none is
string namedTwice(const(string)[] ids) pure nothrow @nogc
{
    foreach (i, id; ids)
        foreach (before; ids[0 .. i])
            if (before == id)
                return id;
    return null;
}

private Exception wrong(string message)
{
    import log_algebra.core_error : badArgument;

    return badArgument("key", message);
}

version (unittest)
{
    import log_algebra.core_error : CoreErrorKind, CoreException;

    private CoreErrorKind errorOf(lazy Key make)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(make());
        assert(e !is null, "no error");
        return e.error.kind;
    }

    private PortableRegex re(string pattern)
    {
        return PortableRegex.parse(pattern);
    }
}

@("Key.byColumns: the ids of some columns, at least one")
unittest
{
    const key = Key.byColumns(["app", "ctx"]);
    assert(key.kind == KeyKind.columns && key.columns == ["app", "ctx"]);
    assert(errorOf(Key.byColumns(null)) == CoreErrorKind.badArgument);
    assert(errorOf(Key.byColumns(["app", "ctx", "app"])) == CoreErrorKind.badArgument, "a column twice");
    assert(Key.none.kind == KeyKind.none);
}

@("Key.byExtract: a group both expressions have, by number or by name")
unittest
{
    const byNumber = Key.byExtract(re(`start (\d+)`), re(`end (\d+)`), 1);
    assert(byNumber.kind == KeyKind.extract && byNumber.openGroup == 1 && byNumber.closeGroup == 1);
    assert(Key.byExtract(re(`start`), re(`end`), 0).kind == KeyKind.extract, "0 is the whole match");
    const byName = Key.byExtract(re(`(x)?start (?<id>\d+)`), re(`end (?<id>\d+)`), "id");
    assert(byName.openGroup == 2 && byName.closeGroup == 1, "the name's number in each");
    assert(byNumber.column is null, "the text of the record by default");
    assert(Key.byExtract(re(`(\d+)`), re(`(\d+)`), 1, "ctx").column == "ctx");
}

@("Key.byExtract: a group one of the expressions hasn't is a wrong argument")
unittest
{
    assert(errorOf(Key.byExtract(re(`start (\d+)`), re(`end`), 1)) == CoreErrorKind.badArgument);
    assert(errorOf(Key.byExtract(re(`start (?<id>\d+)`), re(`end (\d+)`), "id")) == CoreErrorKind.badArgument);
    assert(errorOf(Key.byExtract(re(`s(?<id>\d+)`), re(`e(?<id>\d+)`), "nope")) == CoreErrorKind.badArgument);
}

version (unittest)
{
    import log_core.log_message : LogMessage;

    // The records of `lines` decoded by `format` (plain text if null)
    private LogMessage!wchar[] decoded(string lines, imported!"log_core.log_format".LogFormat format = null)
    {
        import domain.index.test_store : storeOf, TestSource;

        auto store = storeOf(new TestSource(lines), format);
        auto all = new LogMessage!wchar[store.records.length];
        foreach (i, ref msg; all)
            assert(store.records.decode(i, msg));
        return all;
    }

    private const(imported!"log_core.log_format".ColumnInfo)[] canColumns()
    {
        import formats.can.candump : CandumpFormat;

        return new CandumpFormat().columns;
    }
}

@("CompiledKey: by columns, the same hash for the same values, as an opening and as a closing record")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto msgs = decoded("(1.0) can0 123#00\n(2.0) can1 123#00\n(3.0) can0 456#00\n", new CandumpFormat());
    const key = compile(Key.byColumns(["channel"]), canColumns, "blocks");
    ulong a, b, c, closing;
    assert(key.openKey(msgs[0], a) && key.openKey(msgs[1], b) && key.openKey(msgs[2], c));
    assert(a == c && a != b);
    assert(key.closeKey(msgs[0], closing) && closing == a);
    const both = compile(Key.byColumns(["channel", "id"]), canColumns, "blocks");
    assert(both.openKey(msgs[0], a) && both.openKey(msgs[2], c) && a != c);
}

@("CompiledKey: by extract, the group of its own expression in each record; none found, no key")
unittest
{
    auto msgs = decoded("start 42\nend 42\nstart x\nend 7\n");
    const key = compile(Key.byExtract(PortableRegex.parse(`start (\d+)`), PortableRegex.parse(`end (\d+)`), 1), null,
        "blocks");
    ulong opened, closed, other;
    assert(key.openKey(msgs[0], opened) && key.closeKey(msgs[1], closed) && opened == closed);
    assert(!key.openKey(msgs[2], other), "no group: no key");
    assert(!key.closeKey(msgs[0], other), "the closing expression on an opening record");
    assert(key.closeKey(msgs[3], other) && other != opened);
}

@("CompiledKey: by extract in a text column")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto msgs = decoded("(1.0) can0 123#00\n(2.0) can1 123#00\n", new CandumpFormat());
    const key = compile(Key.byExtract(PortableRegex.parse(`can(\d)`), PortableRegex.parse(`can(\d)`), 1, "channel"),
        canColumns, "blocks");
    ulong a, b;
    assert(key.openKey(msgs[0], a) && key.openKey(msgs[1], b) && a != b);
}

@("compile: no key pairs every record; a column not there or not of text is a wrong argument, named by the operation")
unittest
{
    import log_algebra.core_error : CoreException;
    import std.exception : collectException;

    auto msgs = decoded("x\n");
    ulong hash;
    assert(compile(Key.none, null, "blocks").openKey(msgs[0], hash));
    foreach (bad; [Key.byColumns(["nope"]),
            Key.byExtract(PortableRegex.parse(`(\d)`), PortableRegex.parse(`(\d)`), 1, "id"),
            Key.byExtract(PortableRegex.parse(`(\d)`), PortableRegex.parse(`(\d)`), 1, "nope")])
    {
        auto e = collectException!CoreException(compile(bad, canColumns, "gapRuns"));
        assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "gapRuns");
    }
}
