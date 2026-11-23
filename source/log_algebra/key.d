//! The key that pairs the records of blocks and sessions (and later the requests and answers
//! of an ASOF join): none, the values of some columns, or a value extracted from the opening
//! record and from the closing one, which must be equal. A description checked when it is
//! made; the values are taken when an expression is evaluated.
module log_algebra.key;

import utils.portable_regex : PortableRegex;

//! What a key is made of
enum KeyKind
{
    none, //!< no key: all the records pair with each other
    columns, //!< the values of `Key.columns`
    extract, //!< a group of `Key.open` in the opening record, of `Key.close` in the closing one
}

//! A key of blocks and sessions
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
    //! @throws CoreException (badArgument) if there is none
    static Key byColumns(immutable(string)[] ids)
    {
        if (ids.length == 0)
            throw wrong("a key of columns names at least one column");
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
