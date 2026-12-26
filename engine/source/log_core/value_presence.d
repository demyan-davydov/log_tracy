//! ValuePresence: whether a record has a value in a text or an enum column. The one place that tells it, for the count of the
//! records by value (domain/index/statistics_counts) and for the filter by those values (log_core/rule_filter): what is
//! counted as no value is what the filter hides as such.
module log_core.value_presence;

import log_core.log_format : ColumnInfo, ColumnKind;
import log_core.log_message : LogMessage;

struct ValuePresence
{
    ColumnKind kind;
    int field = -1;
    private wstring _noneText;
    private size_t _labels;

    //! @param column - of the kind Text or Enum
    this(ref const ColumnInfo column) pure
    in (column.kind == ColumnKind.Text || column.kind == ColumnKind.Enum)
    {
        import std.conv : to;

        kind = column.kind;
        field = column.field;
        _noneText = column.noneText.to!wstring;
        _labels = column.labels.length;
    }

    //! @returns false for a record without the field, with an empty text or the one the format writes for none
    //!   (ColumnInfo.noneText), or with a number that has no label
    bool of(scope ref const(LogMessage!wchar) msg) const pure nothrow @nogc
    {
        if (!msg.hasField(field))
            return false;
        if (kind == ColumnKind.Enum)
            return cast(ulong) msg.number(field) < _labels;
        const text = msg.text(field);
        return text.length && (_noneText.length == 0 || text != _noneText);
    }
}

@("ValuePresence: no field, no text, the text for none and a number without a label are no value")
unittest
{
    import log_core.log_message : TimeKind;

    const app = ColumnInfo("app", "App", ColumnKind.Text, 0, noneText: "-");
    const ctx = ColumnInfo("ctx", "Ctx", ColumnKind.Text, 0);
    const type = ColumnInfo("type", "Type", ColumnKind.Enum, 1, TimeKind.None, 0, ["LOG", "CTRL"]);

    bool has(ref const ColumnInfo column, string text, long number)
    {
        LogMessage!wchar msg;
        msg.beginRecord();
        if (text !is null)
            msg.setText(0, text);
        if (number != long.min)
            msg.setNumber(1, number);
        return ValuePresence(column).of(msg);
    }

    assert(has(app, "A", 0) && has(ctx, "-", 0), "a dash of a column that doesn't say so is a value");
    assert(!has(app, null, 0) && !has(app, "", 0) && !has(app, "-", 0));
    assert(has(type, "", 0) && has(type, "", 1));
    assert(!has(type, "", long.min) && !has(type, "", 2) && !has(type, "", -1));
}
