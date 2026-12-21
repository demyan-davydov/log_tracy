//! Records of a log as the answers name them: a range of record numbers in the text (`[#10, #20)`, to
//! excluded) and intervals of records in the data of an answer (`[[from, to], ...]`), the same in every
//! answer: of a record set of a program, of a finding, of the records a tab of the user selected.
module mcp.tools.record_range;

import std.json : JSONValue;

//! @returns the records [from, to) as an answer says them: `[#10, #20)`, to excluded
string recordsText(size_t from, size_t to)
{
    import std.format : format;

    return format!"[#%s, #%s)"(from, to);
}

//! @returns intervals of records as the data of an answer: [[from, to], ...], to excluded, as
//!   the answers give them all
JSONValue rangesData(R)(R intervals)
{
    JSONValue[] ranges;
    foreach (i; intervals)
        ranges ~= JSONValue([JSONValue(cast(long) i.first), JSONValue(cast(long) i.last + 1)]);
    return JSONValue(ranges);
}
