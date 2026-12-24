//! What a log table tells the script and answers it, as the JSON the script parses (resources/log-table-view.js): a row the user
//! chose, what the mouse did to a title or a cell, a copy cut by its limit, the current row, what is at a point. A row in them is
//! valid only at the moment it is told (the head of a stream's log may go from the top meanwhile): the script keeps the message
//! (`id`), never the row. Free of Sciter: the behavior
//! (ui/log_table_behavior) reads the facts off the table and sends the text.
module ui.table_messages;

import ptable.ports : Rect;
import ptable.selection : CopiedRows;
import ptable.tablehit : HitKind, TableHit;
import ptable.table : PointerAction, PointerMessage, PointerTarget, TargetKind;
import std.json : JSONValue;

/// What is at a point of the table (`TableHit.toJson`) with the message of its cell (`id`) if it has one: the script keeps the message,
/// a row is valid only at the moment it is told (the head of a stream's log may go meanwhile)
string hitJson(in TableHit hit, bool hasId, ulong id)
{
    auto json = hit.toJsonValue();
    if (hasId)
        json["id"] = id;
    return json.toString;
}

/// A row was selected by the user, the other table follows it: which table, the item, the message, and whether it may move on
string rowChosenJson(size_t table, size_t row, ulong id, bool delayed)
{
    JSONValue chosen = ["table": JSONValue(table), "row": JSONValue(row), "id": JSONValue(id), "delayed": JSONValue(delayed)];
    return chosen.toString;
}

/// What the behavior reads for a `PointerMessage` before it tells the script
struct PointerReads
{
    bool row; /// the message of the cell and whether it is anchored: a click on a cell only (an enter comes at every frame of a scroll)
    bool place; /// where the thing is: not for a leave nor a cancel, which name the thing as it was entered or pressed (its row may be another by now)
}

/// What the behavior reads for `event`
PointerReads readsOf(in PointerMessage event) pure nothrow @nogc @safe
{
    return PointerReads(event.action == PointerAction.click && event.target.kind == TargetKind.cell, event.action != PointerAction.leave && event.action != PointerAction.cancel);
}

/// What the mouse did to a thing of a table (`ptable` `PointerMessage`): which table, `type` enter / leave / down / up / click / cancel, `kind` header / cell, the
/// column (`column` its id, `index` its index in the model's columns), of a cell its `row`, and its message `id` with whether it is
/// `anchored` when the behavior read them (`id` null: not read, it reads them for a click on a cell, and tells no click on a row that is gone), and where the thing is in the table
/// (`rect`; `area` null: not known or not told); `hint` of a title with a date stuck over it: the order of the date
string pointerJson(size_t table, in PointerMessage event, string column, const(ulong)* id, bool anchored, const(Rect)* area, string hint = null)
{
    import std.conv : to;

    JSONValue v = ["table": JSONValue(table), "type": JSONValue(event.action.to!string), "column": JSONValue(column),
        "index": JSONValue(event.target.column)];
    v["kind"] = event.target.kind == TargetKind.cell ? "cell" : "header";
    if (event.target.kind == TargetKind.cell)
    {
        v["row"] = event.target.row;
        if (id !is null)
        {
            v["id"] = *id;
            v["anchored"] = anchored;
        }
    }
    if (hint !is null)
        v["hint"] = hint;
    if (area !is null)
        v["rect"] = [area.x, area.y, area.w, area.h];
    return v.toString;
}

/// A copy, of rows or of the text selected, stopped at the limit of the copy: how many rows of how many went to the clipboard, and
/// whether only the beginning of the first one did (`part`)
string copyCutJson(size_t table, const CopiedRows rows)
{
    JSONValue cut = ["table": JSONValue(table), "copied": JSONValue(rows.copied), "total": JSONValue(rows.asked), "part": JSONValue(rows.part)];
    return cut.toString;
}

/// The current row of a table and its message; "null" when it has none
string currentRowJson(bool has, long row, ulong id)
{
    return has ? JSONValue(["row": JSONValue(row), "id": JSONValue(id)]).toString : "null";
}

@("hitJson: a cell carries its message, what has none is as the table told it")
unittest
{
    TableHit cell;
    cell.kind = HitKind.cell;
    cell.row = 4;
    const json = parseOf(hitJson(cell, true, 1234));
    assert(json["id"].integer == 1234 && json["row"].integer == 4);
    TableHit header;
    header.kind = HitKind.header;
    assert(hitJson(header, false, 0) == header.toJson);
}

@("rowChosenJson: the table, the row, the message and whether it may move on")
unittest
{
    const json = parseOf(rowChosenJson(2, 15, 1234, true));
    assert(json["table"].integer == 2 && json["row"].integer == 15 && json["id"].integer == 1234 && json["delayed"].boolean);
}

@("readsOf: a click on a cell reads its row, a leave reads nothing, an enter and a click its place")
unittest
{
    alias ev = (PointerAction action, PointerTarget target) => PointerMessage(action, target);
    assert(readsOf(ev(PointerAction.click, PointerTarget.cell(1, 0))) == PointerReads(true, true));
    assert(readsOf(ev(PointerAction.click, PointerTarget.header(0))) == PointerReads(false, true), "a title has no row");
    assert(readsOf(ev(PointerAction.enter, PointerTarget.cell(1, 0))) == PointerReads(false, true));
    assert(readsOf(ev(PointerAction.leave, PointerTarget.cell(1, 0))) == PointerReads(false, false));
    assert(readsOf(ev(PointerAction.leave, PointerTarget.header(0))) == PointerReads(false, false));
    assert(readsOf(ev(PointerAction.cancel, PointerTarget.cell(1, 0))) == PointerReads(false, false), "the cell of the press may be another one by now");
}

@("pointerJson: a cell clicked, with its message and its place when they are known")
unittest
{
    const area = Rect(1, 2, 30, 16);
    const ulong id = 99;
    const click = PointerMessage(PointerAction.click, PointerTarget.cell(7, 2));
    auto json = parseOf(pointerJson(1, click, "anchor", &id, true, &area));
    assert(json["table"].integer == 1 && json["type"].str == "click" && json["kind"].str == "cell" && json["column"].str == "anchor"
        && json["index"].integer == 2 && json["row"].integer == 7 && json["id"].integer == 99 && json["anchored"].boolean);
    assert(json["rect"].array.length == 4 && json["rect"][2].floating == 30);
    json = parseOf(pointerJson(1, click, "anchor", null, false, null));
    assert("id" !in json && "anchored" !in json && "rect" !in json, "the row is gone, no place: none told");
}

@("pointerJson: a title entered and left: its column, no row")
unittest
{
    const area = Rect(40, 0, 30, 21);
    auto json = parseOf(pointerJson(3, PointerMessage(PointerAction.enter, PointerTarget.header(4)), "ecu", null, false, &area));
    assert(json["type"].str == "enter" && json["kind"].str == "header" && json["column"].str == "ecu" && json["index"].integer == 4
        && "row" !in json && "id" !in json && json["rect"][0].floating == 40);
    json = parseOf(pointerJson(3, PointerMessage(PointerAction.leave, PointerTarget.header(4)), "ecu", null, false, &area));
    assert(json["type"].str == "leave");
}

@("pointerJson: a title with a date stuck over it carries the hint of what is written there")
unittest
{
    const area = Rect(40, 0, 90, 21);
    const enter = PointerMessage(PointerAction.enter, PointerTarget.header(2));
    auto json = parseOf(pointerJson(3, enter, "time", null, false, &area, "YYYY/MM/DD"));
    assert(json["kind"].str == "header" && json["hint"].str == "YYYY/MM/DD");
    assert("hint" !in parseOf(pointerJson(3, enter, "time", null, false, &area)));
}

@("copyCutJson: how many rows went to the clipboard of how many, or a part of one")
unittest
{
    const json = parseOf(copyCutJson(3, CopiedRows(120, 5000)));
    assert(json["table"].integer == 3 && json["copied"].integer == 120 && json["total"].integer == 5000 && !json["part"].boolean);
    assert(parseOf(copyCutJson(3, CopiedRows(1, 1, true)))["part"].boolean);
}

@("currentRowJson: the row and its message, null when there is none")
unittest
{
    const json = parseOf(currentRowJson(true, 42, 4242));
    assert(json["row"].integer == 42 && json["id"].integer == 4242);
    assert(currentRowJson(false, 0, 0) == "null");
}

version (unittest)
{
    private JSONValue parseOf(string text)
    {
        import std.json : parseJSON;

        return parseJSON(text);
    }
}
