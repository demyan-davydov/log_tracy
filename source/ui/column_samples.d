//! The values of the first record of a log under the headers of its columns in the Settings: "C2" says nothing of what
//! the column has. Only of the columns the log itself tells (ColumnInfo.lineStart); the others have examples of their own
//! in resources/settings.htm.
module ui.column_samples;

import domain.index.record_store : Records;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;

//! @returns by the id of the column its value in the first of `records`; none if there is no record yet or it can't be read
string[string] columnSamples(in Records records, const(ColumnInfo)[] columns)
{
    LogMessage!wchar msg;
    if (records.first >= records.length || !records.decode(records.first, msg) || records.lost)
        return null;
    return samplesOf(msg, columns);
}

private string[string] samplesOf(ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns)
{
    import ui.dom_text : safeForDom;

    string[string] samples;
    foreach (ref column; columns)
        if (column.lineStart.length && msg.hasField(column.field) && msg.text(column.field).length)
            samples[column.id] = safeForDom(shortened(msg.text(column.field)));
    return samples;
}

// The most characters a sample is shown with
private enum longestSample = 16;

// A long value would stretch the strip of the columns
private string shortened(const(wchar)[] text)
{
    import std.conv : to;
    import std.range : take, walkLength;
    import std.utf : byDchar;

    if (text.byDchar.take(longestSample + 1).walkLength <= longestSample)
        return text.byDchar.to!string;
    return text.byDchar.take(longestSample - 1).to!string ~ "…";
}

@("columnSamples: the values of the columns the log tells, a long one cut, none of a line without them")
unittest
{
    import formats.custom_text.format : customTextFormatInfo;
    import formats.registry : createFormat;
    import log_core.log_format : FormatChoice;
    import std.algorithm.searching : endsWith, startsWith;
    import std.array : replicate;
    import std.range : walkLength;

    auto choice = FormatChoice(customTextFormatInfo.id);
    choice.lineTemplate = "{time:ymd} [{word}] {level} {word}: {rest}";
    const format = createFormat(choice, null);
    string[string] of(string line)
    {
        LogMessage!wchar msg;
        assert(format.decode(msg, cast(const(ubyte)[]) line));
        return samplesOf(msg, format.columns);
    }

    assert(of("2026-10-24 07:56:01 [main] INFO net: up") == ["c2": "main", "c4": "net"]);
    const name = "name".replicate(longestSample / 2); // longer than a sample may be
    const cut = of("2026-10-24 07:56:01 [" ~ name ~ "] INFO net: up")["c2"];
    assert(cut.walkLength == longestSample && cut.endsWith("…") && name.startsWith(cut[0 .. $ - "…".length]), cut);
    assert(of("a banner").length == 0);
    assert(columnSamples(Records.init, format.columns).length == 0, "nothing read yet");
}
